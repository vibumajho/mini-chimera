/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * The realtime render kernel: command drain, the merged event walk over
 * every source (the legacy schedule ring, carried leftovers, a caller
 * node array and the AUv3 AURenderEvent list), engine segment rendering,
 * the streaming linear resampler and output writing. See
 * `ChimeraRenderEngine` for the threading disciplines; all code here runs
 * on the single realtime thread.
 *
 * Resampling model (host rate != 44100), documented once here:
 *
 *   The engine advances in whole frames at 44100; the host consumes
 *   `frameCount` frames at its own rate. A persistent pair of engine
 *   samples — the last consumed one and its successor — plus a phase in
 *   [0, 1) describe where the next host output reads on the engine's
 *   timeline: position = (consumed - 1) + phase. Each output advances the
 *   position by 44100 / hostRate; whenever the phase crosses 1, the pair
 *   slides forward one engine sample. A block renders exactly the engine
 *   frames the pair will slide over, plus one lookahead sample, so the
 *   pair is always fully materialized; nothing is ever read beyond the
 *   rendered scratch plus the one retained history sample, and the
 *   stream never resets between blocks (arbitrary block sizes and
 *   phases continue exactly).
 *
 *   Each host event offset maps to its nearest engine sample for the
 *   engine segment boundaries (the segments render in event order), and
 *   the output gain applies after resampling, so amplitude and gain
 *   changes land at exact host offsets regardless of the rate — a gain
 *   ramp interpolates per host sample on the same rule (deterministic at
 *   every rate, exact on the host grid), while engine-parameter ramps
 *   step on the ramp-anchored grid mapped to the engine timeline.
 *
 *   Added latency: linear interpolation needs one engine sample of
 *   lookahead (the pair's successor), and a block-start event can only
 *   act from the first not-yet-rendered engine frame. Together the engine
 *   runs at most ~2 engine samples (~45 us at 44100) ahead of the output
 *   stream; mid-block events land within half an engine sample of their
 *   mapped position. At 44100 the direct path renders exactly frameCount
 *   frames with events at exact offsets and zero added latency.
 *
 *   Non-finite engine output: the engine zeroes the segment it was
 *   rendering; those zeros are kept, `chimera_reset` recovers the
 *   instance immediately (no allocation), the active note/preview state
 *   clears, and the rest of the block renders from silence. The render
 *   call still returns `noErr`.
 */

import AVFoundation
import AudioToolbox
import ChimeraBridge
import ChimeraCore
import ChimeraEngine

extension ChimeraRenderEngine {
    // MARK: - render entries

    /// Renders one block. Call from the single realtime thread.
    ///
    /// - Parameters:
    ///   - frameCount: frames to render this block; must not exceed the
    ///     `maximumFrames` given at allocation.
    ///   - timestampSampleTime: the block's first sample time on the
    ///     host clock (the AU render block's `timestamp.pointee.mSampleTime`);
    ///     AURenderEvent offsets are relative to it, and it is the sample
    ///     time handed to the MIDI emitter.
    ///   - output: the host's `AudioBufferList`. Two noninterleaved
    ///     Float32 channels are the supported configuration (the AU's bus
    ///     owns that); whatever buffers are actually present are written
    ///     robustly, and a null `mData` is substituted with preallocated
    ///     owned stereo buffers by updating the list's pointer and byte
    ///     size in place.
    ///   - events: the head of the time-ordered `AURenderEvent` list.
    ///     `.parameter`, `.parameterRamp` and legacy `.MIDI` are walked;
    ///     SysEx and MIDIEventList (UMP) are ignored — MIDI stays
    ///     protocol 1.0. This list merges, in sample-offset order, with
    ///     everything queued through
    ///     `scheduleMIDIEvent(status:data1:data2:offsetSampleFrame:)` and
    ///     `scheduleParameterEvent(address:value:offsetSampleFrame:)`.
    ///     A `.parameterRamp` ramps from the parameter's current value at
    ///     the event's sample time to its value across
    ///     `rampDurationSampleFrames` — sample-interpolated (per output
    ///     sample for the master gain, on a ramp-anchored 32-frame grid
    ///     for engine parameters, its end index at the ramp's end for
    ///     pronunciation), continuing exactly across blocks.
    ///   - midiEmitter: called synchronously, on the realtime thread, for
    ///     every message the engine emits to the MIDI output: the
    ///     pronunciation NRPN of an explicit UI `selectPhoneme` send,
    ///     and the preview-note exchange (the phoneme snapshot, the
    ///     pitch bend, note-on/off) driven by the kernel's actual preview
    ///     state transitions. The closure must be
    ///     realtime-safe and returns whether the message was accepted for
    ///     delivery — a false return means the transport refused it; the
    ///     kernel tracks a refused note-off/cleanup as owed and re-attempts
    ///     it at a later render's cycle start, so a refusal can never
    ///     strand a note on the receiver. Incoming NRPN, host parameter
    ///     automation and ordinary host notes never emit. When nil,
    ///     selections and previews still apply — nothing is delivered and
    ///     nothing is claimed as emitted.
    /// - Returns: `noErr`, or `kAudioUnitErr_Uninitialized` when
    ///   unallocated (available buffers zeroed), or
    ///   `kAudioUnitErr_TooManyFramesToProcess` for an oversized block.
    public func render(frameCount: AUAudioFrameCount,
                       timestampSampleTime: AUEventSampleTime,
                       output: UnsafeMutablePointer<AudioBufferList>,
                       events: UnsafePointer<AURenderEvent>?,
                       midiEmitter: ChimeraMIDIOutputEmitter? = nil) -> AUAudioUnitStatus {
        renderInternal(frameCount: frameCount,
                       timestampSampleTime: timestampSampleTime,
                       output: output,
                       list: events,
                       extra: nil,
                       extraCount: 0,
                       midiEmitter: midiEmitter)
    }

    /// Renders one block from caller-owned scheduled event nodes — the
    /// AUv2 adapter path. Call from the single realtime thread.
    ///
    /// Equivalent to the AURenderEvent overload, except realtime events
    /// come from `scheduledEvents` (block-relative offsets, AUv2
    /// convention) instead of an event list; the internal schedule ring
    /// and this block's carried events merge with them in offset order.
    /// An offset beyond the block applies at the block's end. No
    /// Foundation objects are needed to build the nodes and nothing is
    /// allocated here; `midiEmitter` has the same contract as above.
    public func render(frameCount: AUAudioFrameCount,
                       timestampSampleTime: AUEventSampleTime,
                       output: UnsafeMutablePointer<AudioBufferList>,
                       scheduledEvents: UnsafePointer<ChimeraAudioScheduledEvent>?,
                       scheduledEventCount: Int,
                       midiEmitter: ChimeraMIDIOutputEmitter? = nil) -> AUAudioUnitStatus {
        renderInternal(frameCount: frameCount,
                       timestampSampleTime: timestampSampleTime,
                       output: output,
                       list: nil,
                       extra: scheduledEvents,
                       extraCount: max(0, scheduledEventCount),
                       midiEmitter: midiEmitter)
    }

    /// The one implementation behind both render entries.
    private func renderInternal(frameCount: AUAudioFrameCount,
                                timestampSampleTime: AUEventSampleTime,
                                output: UnsafeMutablePointer<AudioBufferList>,
                                list: UnsafePointer<AURenderEvent>?,
                                extra: UnsafePointer<ChimeraAudioScheduledEvent>?,
                                extraCount: Int,
                                midiEmitter: ChimeraMIDIOutputEmitter?) -> AUAudioUnitStatus {
        guard frameCount > 0 else { return noErr }
        guard engine != nil, scratch != nil, outMono != nil else {
            zeroAvailableBuffers(output, frameCount: Int(frameCount))
            return kAudioUnitErr_Uninitialized
        }
        guard frameCount <= maximumFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        let frames = Int(frameCount)

        // The preview MIDI output's cycle-start settle: a cleanup owed
        // from a previous cycle (its transport refused the note-off) is
        // re-attempted FIRST — before any new command can emit a note-on
        // — and an undelivered preview establishment follows. See
        // `settlePreviewOutput(blockTimestamp:midiEmitter:)`.
        settlePreviewOutput(blockTimestamp: timestampSampleTime, midiEmitter: midiEmitter)

        // Commands drained at the start of the block, FIFO, without
        // allocation; a producer holding the queue lock merely defers the
        // leftovers to the next block.
        drainCommands(blockTimestamp: timestampSampleTime, midiEmitter: midiEmitter)

        // The schedule ring snapshot for this block: everything published
        // before the render belongs to it.
        let ringTail = beginScheduleBlock()

        let buffers = UnsafeMutableAudioBufferListPointer(output)
        substituteOwnedBuffers(buffers, frameCount: frames)

        if isDirectRate {
            renderDirectBlock(frames, list: list, extra: extra, extraCount: extraCount,
                               timestamp: timestampSampleTime, ringTail: ringTail,
                               midiEmitter: midiEmitter)
            headFramesSincePublish &+= Int64(frames)
            writeOut(buffers, frameCount: frames, source: scratch!)
        } else {
            headFramesSincePublish &+= renderResampledBlock(frames, list: list, extra: extra, extraCount: extraCount,
                                                            timestamp: timestampSampleTime, ringTail: ringTail,
                                                            midiEmitter: midiEmitter)
            writeOut(buffers, frameCount: frames, source: outMono!)
        }

        // Ramps still running carry into the next block: re-anchored at
        // this boundary (the exactly interpolated value there becomes the
        // new start value, the remaining frames the new duration, the
        // grid anchor preserved) and their block-boundary value published
        // to the mirror.
        carryRampsAcrossBlock(frameCount: frames)

        maybePublishHead()
        let started = chimera_is_started(engine) != 0
        publishCurrentPitch(sounding: started)
        publishSelectionAndStarted(started: started)
        return noErr
    }

    /// Head publication: builds the midsagittal head into the
    /// preallocated scratch and publishes it through the two-slot
    /// seqlock, at most once per `headPublishInterval` rendered engine
    /// frames (30 Hz at the engine rate). A failed build (non-finite
    /// geometry) simply skips this publish; the previous frame stays.
    private func maybePublishHead() {
        guard headFramesSincePublish >= Self.headPublishInterval else { return }
        headFramesSincePublish = 0
        guard let engine, let headSnapshot, let headScratch else { return }
        if chimera_build_head(engine, headScratch) == CHIMERA_OK {
            chimera_bridge_snapshot_publish(headSnapshot, headScratch)
        }
    }

    // MARK: - command drain

    /// Drains the whole queue (bounded by its capacity) without
    /// allocation. `try_pop` returning 0 means empty or a briefly held
    /// producer lock: stop and retry next block.
    private func drainCommands(blockTimestamp: AUEventSampleTime,
                               midiEmitter: ChimeraMIDIOutputEmitter?) {
        var drained: UInt32 = 0
        var command = ChimeraBridgeCommand()
        while drained < Self.drainBound {
            if chimera_bridge_queue_try_pop(queue, &command) != 1 { break }
            applyCommand(command, blockTimestamp: blockTimestamp, midiEmitter: midiEmitter)
            drained &+= 1
        }
    }

    private func applyCommand(_ command: ChimeraBridgeCommand,
                              blockTimestamp: AUEventSampleTime,
                              midiEmitter: ChimeraMIDIOutputEmitter?) {
        switch ChimeraAudioCommandKind(rawValue: command.kind) {
        case .parameter:
            // The producer already validated, clamped and mirrored the
            // accepted target; apply to the engine silently. An immediate
            // change cancels any ramp active on the address (the AU
            // convention: the newest event on a parameter owns it).
            if command.address < ChimeraAudioMirrorSlot.parameterCount {
                cancelRamp(for: AUParameterAddress(command.address))
                setEngineParameter(Int(command.address), value: command.value, mirror: false)
            }
        case .bodyMix:
            let gender = command.value
            let age = Float(bitPattern: command.auxiliary)
            guard gender.isFinite, age.isFinite else { return }
            applyBodyMix(gender: gender, age: age)
        case .selectPhoneme:
            guard let phoneme = Pronunciation(rawValue: UInt8(truncatingIfNeeded: command.address)) else { return }
            // auxiliary bit 0: emit; bits 8...15: channel.
            let emit = command.auxiliary & 1 == 1
            let channel = min(UInt8(truncatingIfNeeded: command.auxiliary >> 8), 15)
            selectPhoneme(phoneme, emit: emit, channel: channel,
                          midiEmitter: midiEmitter, blockTimestamp: blockTimestamp, mirror: false)
        case .previewStart:
            if let phoneme = Pronunciation(rawValue: UInt8(truncatingIfNeeded: command.address)) {
                applyPreviewStart(phoneme, hz: command.value,
                                  blockTimestamp: blockTimestamp, midiEmitter: midiEmitter)
            }
        case .previewStop:
            applyPreviewStop(blockTimestamp: blockTimestamp, midiEmitter: midiEmitter)
        case .manualPitch:
            applyManualPitch(command.value, blockTimestamp: blockTimestamp, midiEmitter: midiEmitter)
        case .reset:
            applyResetCommand(blockTimestamp: blockTimestamp, midiEmitter: midiEmitter)
        case nil:
            break // a kind from a future producer: ignored
        }
    }

    // MARK: - realtime event application

    /// Applies one normalized realtime event (any source): an immediate
    /// parameter change, a parameter ramp registration, or a complete
    /// 3-byte MIDI message. Events apply at their own walk position; the
    /// AU convention that the newest event on a parameter owns it holds:
    /// an immediate change cancels any ramp active on the address, and a
    /// new ramp replaces it. `time` is the event's absolute sample time
    /// (the preview MIDI output's cleanup on a takeover or panic stamps
    /// there); `midiEmitter` is the render call's output emitter.
    private func applyRealtimeEvent(_ event: RealtimeEvent,
                                    at time: AUEventSampleTime,
                                    midiEmitter: ChimeraMIDIOutputEmitter?) {
        if event.isMIDI {
            applyMIDIEvent(status: event.status, d1: event.data1, d2: event.data2,
                           at: time, midiEmitter: midiEmitter)
        } else if event.isRamp {
            registerRamp(address: event.address, explicitStart: event.startValue, endValue: event.value,
                         fromCurrent: event.rampFromCurrent, duration: event.durationInFrames,
                         at: event.rawOffset)
        } else {
            cancelRamp(for: event.address)
            applyParameter(address: event.address, value: event.value, mirror: !event.optimistic)
        }
    }

    /// Host parameter routing: addresses `0...28` are engine parameters,
    /// the pronunciation address selects a phoneme (the canonical
    /// automation quantization of the value — clamp `0...98`, round half
    /// away from zero; nil only for the non-finite values the caller
    /// already refuses), the gain
    /// address the master gain. With `mirror` (host-sourced events,
    /// which never passed through a producer) the accepted value is
    /// mirrored at render; optimistic ring events arrive pre-mirrored
    /// and apply silently. Neither path ever emits MIDI.
    private func applyParameter(address: AUParameterAddress, value: AUValue, mirror: Bool) {
        guard value.isFinite else { return }
        if address < ChimeraAudioAddress.parameterCount {
            setEngineParameter(Int(address), value: value, mirror: mirror)
        } else if address == ChimeraAudioAddress.pronunciation {
            guard let phoneme = Pronunciation(automationValue: value) else { return }
            selectPhoneme(phoneme,
                          emit: false, channel: 0,
                          midiEmitter: nil, blockTimestamp: 0, mirror: mirror)
        } else if address == ChimeraAudioAddress.masterGain {
            setMasterGain(value, mirror: mirror)
        }
    }

    /// Applies one engine parameter (address/index `0...28`): the engine
    /// clamps identically to the producer's static-range clamp. With
    /// `mirror`, the engine-accepted value is stored to the mirror
    /// (host-sourced changes); optimistic events skip it — their
    /// producer already mirrored the same accepted target.
    ///
    /// GENDER/AGE are fixed male: the clamp normalizes every finite
    /// value to 0, so this branch sees (and mirrors) the fixed-male 0
    /// the engine already holds and every write is a same-value no-op —
    /// the engine is never re-seated and a sounding voice is never
    /// disturbed. The morph-preserving handling below is kept verbatim
    /// for a future morphing engine (on engines that stop the active
    /// phoneme at a mix re-seat it restarts the same sounding phoneme,
    /// so a voice never goes silent while `VoiceState` still believes it
    /// plays).
    private func setEngineParameter(_ index: Int, value: Float, mirror: Bool) {
        guard value.isFinite else { return }
        let param = parameter(index)
        if index == Int(CHIMERA_PARAM_GENDER.rawValue) || index == Int(CHIMERA_PARAM_AGE.rawValue) {
            guard let target = clampedParameterValue(index, value) else { return }
            // No-op write: the engine already holds the target; re-seating
            // the mix could only disturb a sounding voice.
            if chimera_get_parameter(engine, param) == target {
                if mirror {
                    mirrorStore(UInt32(index), target)
                }
                return
            }
            let wasStarted = chimera_is_started(engine) != 0
            _ = chimera_set_parameter(engine, param, target)
            preserveSoundingPhoneme(wasStarted: wasStarted)
            if mirror {
                mirrorStore(UInt32(index), chimera_get_parameter(engine, param))
            }
            return
        }
        _ = chimera_set_parameter(engine, param, value)
        if mirror {
            mirrorStore(UInt32(index), chimera_get_parameter(engine, param))
        }
    }

    private func setMasterGain(_ value: Float, mirror: Bool) {
        guard value.isFinite else { return }
        masterGain = min(max(value, ChimeraAudioAddress.masterGainMinimum),
                         ChimeraAudioAddress.masterGainMaximum)
        if mirror {
            mirrorStore(ChimeraAudioMirrorSlot.gain, masterGain)
        }
    }

    /// The atomic gender/age body-mix change (the `.bodyMix` command; its
    /// producer already mirrored both accepted slots). Exactly the
    /// individual GENDER/AGE parameter semantics of
    /// `setEngineParameter(_:value:mirror:)` — with the body mix fixed
    /// male, every finite direct-queue value clamps to 0 here and the
    /// write stays a same-value no-op that can never disturb a sounding
    /// voice. The mix is an immediate change of both sides, so any ramp
    /// active on either is cancelled; the morph-preserve plumbing is kept
    /// verbatim for a future morphing engine.
    private func applyBodyMix(gender: Float, age: Float) {
        guard let targetGender = clampedParameterValue(Int(CHIMERA_PARAM_GENDER.rawValue), gender),
              let targetAge = clampedParameterValue(Int(CHIMERA_PARAM_AGE.rawValue), age) else { return }
        cancelRamp(for: AUParameterAddress(CHIMERA_PARAM_GENDER.rawValue))
        cancelRamp(for: AUParameterAddress(CHIMERA_PARAM_AGE.rawValue))
        if chimera_get_parameter(engine, parameter(Int(CHIMERA_PARAM_GENDER.rawValue))) == targetGender,
           chimera_get_parameter(engine, parameter(Int(CHIMERA_PARAM_AGE.rawValue))) == targetAge {
            return
        }
        let wasStarted = chimera_is_started(engine) != 0
        _ = chimera_set_body_mix(engine, targetGender, targetAge)
        preserveSoundingPhoneme(wasStarted: wasStarted)
    }

    /// Idempotent selection change: the internal selection only moves
    /// when the value actually changes, and a same-value selection is a
    /// pure no-op — no mirror traffic, no engine call, no disturbance of
    /// a sounding voice. When the value changes and a voice sounds, the
    /// sounding phoneme co-articulates to the new one in place
    /// (`chimera_transition`, applied at this event's walk offset — the
    /// segment before it rendered with the old phoneme); while silent
    /// the change only arms the next voice start. A failed transition
    /// leaves the engine and the sounding phoneme untouched — there is
    /// never a `chimera_start` fallback for a selection change, so the
    /// started state is preserved throughout.
    /// With `mirror` (host-sourced changes), the mirror's selection is
    /// published — phoneme word plus a generation bump that preserves
    /// the started bit; optimistic queue/schedule selections were already
    /// mirrored by their producer and apply silently. The explicit UI
    /// emit path is the only thing that ever echoes the pronunciation
    /// NRPN, exactly once per command: the six-message transaction
    /// (selection, dictionary, value, RPN Null pair), carrying the
    /// phoneme's value in the IPA dictionary (CC6 = 127, CC38 = the
    /// shifted raw index / `ipaValue` = `rawValue + 1`, not the
    /// canonical `id`) — incoming NRPN and host parameter automation
    /// never emit.
    private func selectPhoneme(_ phoneme: Pronunciation, emit: Bool, channel: UInt8,
                               midiEmitter: ChimeraMIDIOutputEmitter?,
                               blockTimestamp: AUEventSampleTime,
                               mirror: Bool) {
        if phoneme != selected {
            selected = phoneme
            if mirror {
                optimisticallySelect(phoneme)
            }
            transitionSoundingVoice(to: phoneme)
        }
        if emit, let midiEmitter {
            PronunciationNRPN.forEachMessage(for: phoneme, channel: channel) {
                _ = midiEmitter($0, blockTimestamp)
            }
        }
    }

    /// The mid-note co-articulation of a selection change. While a voice
    /// sounds (a held/sustained host note, a resumed note or a preview —
    /// anything with `chimera_is_started` set), the new phoneme is
    /// transitioned in place: the engine keeps the sounding voice's
    /// pitch, amplitude, gate, pressure and glottis phase and the audio
    /// stays continuous, and on success the voice's sounding phoneme
    /// becomes the new one (so a subsequent body morph retargets the NEW
    /// phoneme). Pitch, amplitude, note identity and the preview flag are
    /// deliberately untouched here. While silent this is never called —
    /// a silent selection keeps arming the next voice start. A transition
    /// failure (the engine rejects the symbol) leaves the engine state
    /// and the sounding phoneme exactly as they were.
    private func transitionSoundingVoice(to phoneme: Pronunciation) {
        guard chimera_is_started(engine) != 0 else { return }
        if chimera_transition(engine, symbols[Int(phoneme.rawValue)]) == CHIMERA_OK {
            voice.soundingPhoneme = phoneme
        }
    }

    // MARK: - MIDI events

    private func applyMIDIEvent(status: UInt8, d1: UInt8, d2: UInt8,
                                at time: AUEventSampleTime,
                                midiEmitter: ChimeraMIDIOutputEmitter?) {
        let channel = status & 0x0F
        let kind = status & 0xF0
        if kind == 0xB0 {
            // Every CC passes through this channel's pronunciation
            // decoder; a valid CC38 under the 0/0 NRPN selection with a
            // stored CC6 selects a phoneme (mirrored, never echoed).
            let message = MIDIChannelVoiceMessage(status: status, controller: d1, value: d2)
            if let phoneme = voice.decoders[Int(channel)].consume(message) {
                selectPhoneme(phoneme, emit: false, channel: channel,
                              midiEmitter: nil, blockTimestamp: 0, mirror: true)
            }
        }
        switch kind {
        case 0x90 where d2 > 0:
            noteOn(channel: channel, note: d1, velocity: d2, at: time, midiEmitter: midiEmitter)
        case 0x80, 0x90: // note-off, and note-on with velocity 0
            noteOff(channel: channel, note: d1)
        case 0xB0:
            controlChange(channel: channel, controller: d1, value: d2,
                          at: time, midiEmitter: midiEmitter)
        case 0xE0:
            pitchBend(channel: channel, lsb: d1, msb: d2)
        default:
            break // pressures and program changes: ignored
        }
    }

    // MARK: notes

    /// Note-on: host notes take precedence over the preview (the audible
    /// preview voice is stopped by the retrigger, and the preview's
    /// emitted MIDI note — if any — is cleaned up exactly once at the
    /// takeover's sample time), the identity enters at the top of the
    /// stack (same key retriggers), and the voice sounds the current
    /// selection at the note's bent pitch with the velocity's linear
    /// amplitude.
    private func noteOn(channel: UInt8, note: UInt8, velocity: UInt8,
                        at time: AUEventSampleTime,
                        midiEmitter: ChimeraMIDIOutputEmitter?) {
        if voice.previewActive {
            // MIDI takeover cancels the preview: the emitted note —
            // if one was delivered — must not strand on the receiver.
            cancelPreviewOutput(at: time, midiEmitter: midiEmitter)
            voice.previewActive = false
        }
        voice.noteOn(channel: channel, note: note, velocity: velocity)
        let identity = VoiceState.identity(channel: channel, note: note)
        voice.audibleIdentity = identity
        startVoiceNote(identity)
    }

    /// Note-off: under a held pedal the identity parks as sustained;
    /// otherwise it leaves the stack. While a preview sounds, the stack
    /// updates silently and the preview keeps playing.
    private func noteOff(channel: UInt8, note: UInt8) {
        let prior = voice.noteOff(channel: channel, note: note)
        guard prior != .inactive else { return }
        guard !voice.previewActive else { return }
        reconcileAudibleVoice()
    }

    /// The audible-voice invariant after any stack mutation (preview
    /// inactive): sound the stack's top identity, retriggering only when
    /// the top actually changed — releasing the current note resumes the
    /// most recent remaining one, else the voice stops (with its release
    /// behaviour, the amplitude retained through it).
    private func reconcileAudibleVoice() {
        guard !voice.previewActive else { return }
        if let top = voice.topIdentity() {
            if voice.audibleIdentity != top {
                voice.audibleIdentity = top
                startVoiceNote(top)
            }
        } else if voice.audibleIdentity != nil {
            voice.audibleIdentity = nil
            chimera_stop(engine)
        }
    }

    /// (Re)starts the audible host voice for one identity: the current
    /// selection at the note's pitch bent by its channel, at its velocity's
    /// linear amplitude. `chimera_start` stops any previous phoneme with
    /// its release behaviour, which is exactly the retrigger. The started
    /// phoneme is recorded as the voice's sounding phoneme — the preserve
    /// path restarts what actually sounds, not a later selection.
    private func startVoiceNote(_ identity: Int) {
        amplitude = Float(voice.velocity(of: identity)) / 127.0
        setVoicePitch(note: VoiceState.note(of: identity), channel: VoiceState.channel(of: identity))
        _ = chimera_start(engine, symbols[Int(selected.rawValue)])
        voice.soundingPhoneme = selected
    }

    /// The body-change preserve path. An actual gender/age/mix change may
    /// stop the engine's active phoneme — legacy engines re-seat the mix
    /// and drop it, morph-preserving engines keep it sounding. The caller
    /// captured `wasStarted` (the engine's own started state) before the
    /// change; afterwards, only when the engine actually dropped the
    /// phoneme while this adapter still owns a sounding voice (a held/
    /// sustained note or a preview) is the very same phoneme restarted
    /// — the legacy fallback. When the engine preserved it, nothing is
    /// touched: no `chimera_start`, no gesture or audio disturbance. A
    /// release tail after note-off has no owning voice and is never
    /// resurrected; taps that already ended intrinsically were not
    /// started and stay that way. The engine preserves an explicitly
    /// set pitch across body changes, and the amplitude, note identity
    /// and preview flag are this adapter's own — none are touched here.
    /// One `chimera_start` at most, only on an actual change: bounded,
    /// allocation-free, realtime-safe.
    private func preserveSoundingPhoneme(wasStarted: Bool) {
        guard wasStarted,
              chimera_is_started(engine) == 0,
              voice.previewActive || voice.audibleIdentity != nil,
              let phoneme = voice.soundingPhoneme else { return }
        _ = chimera_start(engine, symbols[Int(phoneme.rawValue)])
    }

    private func setVoicePitch(note: UInt8, channel: UInt8) {
        let hz = Self.noteHz(note) * Self.bendFactor(voice.bends[Int(channel)])
        _ = chimera_set_pitch(engine, clampedPitch(hz))
    }

    private func controlChange(channel: UInt8, controller: UInt8, value: UInt8,
                               at time: AUEventSampleTime,
                               midiEmitter: ChimeraMIDIOutputEmitter?) {
        switch controller {
        case 64: // sustain pedal
            let down = value >= 64
            voice.sustainDown[Int(channel)] = down
            if !down {
                // Releasing the pedal removes this channel's sustained
                // notes, then the audible voice follows the stack.
                voice.releaseSustained(channel: channel)
                guard !voice.previewActive else { return }
                reconcileAudibleVoice()
            }
        case 120: // all-sound-off (any channel): full clear and reset
            panic(at: time, midiEmitter: midiEmitter)
        case 121: // reset all controllers: bend to center, pedal up
            voice.resetControllers(channel: channel)
            voice.releaseSustained(channel: channel)
            guard !voice.previewActive else { return }
            reconcileAudibleVoice()
            if let audible = voice.audibleIdentity, VoiceState.channel(of: audible) == channel {
                setVoicePitch(note: VoiceState.note(of: audible), channel: channel)
            }
        case 123: // all-notes-off: note-offs for the whole channel
            voice.allNotesOff(channel: channel)
            guard !voice.previewActive else { return }
            reconcileAudibleVoice()
        default:
            break
        }
    }

    private func pitchBend(channel: UInt8, lsb: UInt8, msb: UInt8) {
        // Fixed +/-2 semitones per channel, center 8192.
        let raw = UInt16(lsb & 0x7F) | UInt16(msb & 0x7F) << 7
        voice.bends[Int(channel)] = raw
        if !voice.previewActive, let audible = voice.audibleIdentity,
           VoiceState.channel(of: audible) == channel {
            setVoicePitch(note: VoiceState.note(of: audible), channel: channel)
        }
    }

    /// CC120 and the non-finite watchdog: every note and the preview go,
    /// the engine resets (parameters, pitch and the mix are kept), the
    /// amplitude returns to unity, and the preview's emitted MIDI note —
    /// if any — is cleaned up exactly once at the cancellation's sample
    /// time (a refused cleanup stays owed and is re-attempted at the next
    /// cycle start).
    private func panic(at time: AUEventSampleTime,
                       midiEmitter: ChimeraMIDIOutputEmitter?) {
        cancelPreviewOutput(at: time, midiEmitter: midiEmitter)
        voice.clearAllNotes()
        voice.previewActive = false
        voice.audibleIdentity = nil
        amplitude = 1
        chimera_reset(engine)
    }

    // MARK: - preview and manual pitch

    /// Preview: the given phoneme sounds at the manual pitch; the
    /// audible host voice yields temporarily, the note stack is retained.
    /// The preview's own phoneme becomes the sounding phoneme, so a body
    /// change during the preview preserves it, not the current selection.
    ///
    /// MIDI output: every accepted start presents the preview on the
    /// output at the command's sample offset — a previously emitted note
    /// (a repeated start while one sounds) is cleaned up exactly once
    /// first, then the full sequence (the phoneme NRPN snapshot, the
    /// bend and the note-on, all at that time) plays. A frequency
    /// without a note+bend representation withholds the output (the
    /// boundary is reported through `previewMIDIUnrepresentableCount`);
    /// the local audio always sounds.
    private func applyPreviewStart(_ phoneme: Pronunciation, hz: Float,
                                   blockTimestamp: AUEventSampleTime,
                                   midiEmitter: ChimeraMIDIOutputEmitter?) {
        guard hz.isFinite, hz > 0 else { return } // enqueue validated; the guard stays for direct queue users
        voice.previewActive = true
        voice.audibleIdentity = nil
        amplitude = 1
        _ = chimera_set_pitch(engine, clampedPitch(Double(hz)))
        _ = chimera_start(engine, symbols[Int(phoneme.rawValue)])
        voice.soundingPhoneme = phoneme
        // The output represents the engine's accepted (clamped) pitch.
        previewOutputHz = Double(clampedPitch(Double(hz)))
        // The output's initial snapshot presents THIS phoneme (the
        // preview's own), regardless of the current selection.
        previewOutputPhoneme = phoneme
        if let note = previewEmittedNote {
            // A repeated start replaces the emitted note: one note-off +
            // center bend, exactly once, before the new note-on.
            emitPreviewCleanup(note: note, at: blockTimestamp, via: midiEmitter)
        }
        if previewCleanupDebt {
            // The old note's cleanup was refused: no new note-on until
            // the cycle start settles it (the receiver must never hold
            // two preview notes). The start's full transaction retries
            // then.
            previewOutputRetry = .establish
        } else {
            establishPreviewOutput(at: blockTimestamp, via: midiEmitter, setup: true)
        }
    }

    /// Preview release: resume the most recent held/sustained host note
    /// when one exists, else stop the voice. A stale release after a
    /// takeover (or any other cancellation that already ended the
    /// preview) is a pure no-op — in particular it emits nothing.
    private func applyPreviewStop(blockTimestamp: AUEventSampleTime,
                                  midiEmitter: ChimeraMIDIOutputEmitter?) {
        guard voice.previewActive else { return }
        voice.previewActive = false
        previewOutputHz = nil
        previewOutputPhoneme = nil
        previewOutputRetry = .none
        if let note = previewEmittedNote {
            // The normal release: note-off once, then center bend.
            emitPreviewCleanup(note: note, at: blockTimestamp, via: midiEmitter)
        }
        if let top = voice.topIdentity() {
            voice.audibleIdentity = top
            startVoiceNote(top)
        } else {
            voice.audibleIdentity = nil
            chimera_stop(engine)
        }
    }

    /// Manual pitch: previews only. The render stores the accepted value
    /// as the private preview target and applies it to the engine while a
    /// preview sounds (the block-end publish then mirrors the preview's
    /// live pitch). While a host note sounds neither the engine nor the
    /// pitch mirror is touched — the note owns the actual pitch; while
    /// silent the engine is left alone too, and the producer's optimistic
    /// mirror write (made only while silent) keeps displaying the target.
    ///
    /// MIDI output: a live change during an active preview updates the
    /// emitted pitch — the same nearest note re-bends in place; a changed
    /// note releases the old one (note-off + center bend, exactly once)
    /// and starts the new one with its bend; entering the representable
    /// range starts the output, leaving it cleans up. Never a wrong
    /// pitch: an unrepresentable frequency withholds output instead.
    private func applyManualPitch(_ hz: Float,
                                  blockTimestamp: AUEventSampleTime,
                                  midiEmitter: ChimeraMIDIOutputEmitter?) {
        guard hz.isFinite, hz > 0 else { return }
        manualPitch = clampedPitch(Double(hz))
        guard voice.previewActive else { return }
        _ = chimera_set_pitch(engine, manualPitch)
        let acceptedHz = Double(manualPitch)
        guard previewOutputHz != acceptedHz else { return }
        previewOutputHz = acceptedHz
        if previewCleanupDebt {
            // An owed cleanup precedes any new note-on; once the cycle
            // start settles it, the retune's bend + note-on retry (the
            // snapshot is already on the receiver from the original
            // start).
            previewOutputRetry = .retune
            return
        }
        if let note = previewEmittedNote {
            guard let (newNote, newBend) = PreviewNoteMIDI.noteAndBend(forHz: acceptedHz) else {
                // The preview left the representable range: end the
                // output note; local audio continues. The boundary is
                // reported like any other withheld pitch.
                previewUnrepresentableCount += 1
                emitPreviewCleanup(note: note, at: blockTimestamp, via: midiEmitter)
                previewOutputRetry = .none
                return
            }
            if newNote == note {
                // Same note: the bend alone updates the recorded pitch.
                if emit(PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: newBend),
                        at: blockTimestamp, via: midiEmitter) {
                    previewOutputRetry = .none
                } else {
                    previewOutputRetry = .bendOnly // refreshed at the next cycle start
                }
            } else {
                // Nearest note changed: release the old note, then bend
                // and note-on for the new one (the snapshot is already
                // established on the receiver).
                emitPreviewCleanup(note: note, at: blockTimestamp, via: midiEmitter)
                if previewCleanupDebt {
                    previewOutputRetry = .retune
                } else {
                    establishPreviewOutput(at: blockTimestamp, via: midiEmitter, setup: false)
                }
            }
        } else {
            // Nothing emitted yet (withheld at the boundary, or a refused
            // establishment): start the output if the pitch now has a
            // representation. The full transaction — the receiver may
            // never have received a snapshot.
            establishPreviewOutput(at: blockTimestamp, via: midiEmitter, setup: true)
        }
    }

    /// The reset command: clears every note, the preview, all bends and
    /// pedals, and resets the engine. Parameters, the selection, gain and
    /// the manual pitch survive (`chimera_reset` keeps them). The
    /// preview's emitted MIDI note — if any — is cleaned up exactly once.
    private func applyResetCommand(blockTimestamp: AUEventSampleTime,
                                   midiEmitter: ChimeraMIDIOutputEmitter?) {
        cancelPreviewOutput(at: blockTimestamp, midiEmitter: midiEmitter)
        voice.clearAllNotes()
        voice.previewActive = false
        voice.audibleIdentity = nil
        voice.resetAllControllers()
        amplitude = 1
        chimera_reset(engine)
    }

    // MARK: - preview MIDI output

    /// Emits one channel-voice message at `time` through the render
    /// call's emitter; false means the transport refused it (counted).
    /// Internal: the teardown seam's `finalizePreviewMIDIOutput` shares
    /// it; render-thread use only (or under the AU lifecycle's
    /// no-concurrent-render contract).
    func emit(_ message: MIDIChannelVoiceMessage, at time: AUEventSampleTime,
              via midiEmitter: ChimeraMIDIOutputEmitter?) -> Bool {
        guard let midiEmitter else { return false }
        if midiEmitter(message, time) { return true }
        previewMIDIRefusals += 1
        return false
    }

    /// The cleanup pair for one emitted preview note — the note-off
    /// first, then the center bend — delivered exactly once per emitted
    /// note. Full delivery clears the owed-note slot; a refusal marks the
    /// cleanup debt so the next cycle start re-attempts the pair before
    /// anything else may emit a note-on (re-delivering the note-off is
    /// harmless — the receiver no longer holds the note — and the
    /// re-delivered center bend is idempotent).
    /// Returns true when the pair was fully delivered now.
    /// Internal: the teardown seam's `finalizePreviewMIDIOutput` shares
    /// it; render-thread use only (or under the AU lifecycle's
    /// no-concurrent-render contract).
    @discardableResult
    func emitPreviewCleanup(note: UInt8, at time: AUEventSampleTime,
                            via midiEmitter: ChimeraMIDIOutputEmitter?) -> Bool {
        let off = emit(PreviewNoteMIDI.noteOffMessage(channel: PreviewNoteMIDI.channel, note: note),
                       at: time, via: midiEmitter)
        let bend = emit(PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel,
                                                    bend: PreviewNoteMIDI.centerBend),
                        at: time, via: midiEmitter)
        if off && bend {
            previewEmittedNote = nil
            previewCleanupDebt = false
            return true
        }
        previewCleanupDebt = true
        return false
    }

    /// Establishes the active preview's output at `time`: with `setup`,
    /// the six-message pronunciation NRPN snapshot of the previewed
    /// phoneme first — so a recording starts with the phoneme even when
    /// it was selected before the receiver began recording (re-delivering
    /// the same snapshot on a retry is idempotent for the decoder) —
    /// then the pitch bend and the note-on, all at the establish time. In
    /// that order, stopping at the first refused message (the note-on is
    /// only ever sent after everything before it was delivered). Without
    /// `setup` (a retune continuation) only the bend + note-on are
    /// emitted, at the retune's own time: the snapshot is already on the
    /// receiver from the original start. The owed-note slot is set only
    /// when the note-on was delivered, so the receiver's state is never
    /// invented. A frequency without a representation withholds the
    /// whole transaction (and reports the boundary); a refusal marks the
    /// matching retry shape for the next cycle start. Requires the
    /// cleanup debt to be settled first — the receiver must never hold
    /// two preview notes.
    private func establishPreviewOutput(at time: AUEventSampleTime,
                                        via midiEmitter: ChimeraMIDIOutputEmitter?,
                                        setup: Bool) {
        previewOutputRetry = .none
        guard voice.previewActive, let hz = previewOutputHz,
              previewEmittedNote == nil, !previewCleanupDebt else { return }
        guard let (note, bend) = PreviewNoteMIDI.noteAndBend(forHz: hz) else {
            previewUnrepresentableCount += 1
            return
        }
        var delivered = true
        if setup {
            // The initial phoneme snapshot: the preview's own phoneme,
            // ahead of the note — a receiver that starts recording later
            // still captures which phoneme this note sounds as.
            if let phoneme = previewOutputPhoneme {
                PronunciationNRPN.forEachMessage(for: phoneme,
                                                 channel: PreviewNoteMIDI.channel) {
                    delivered = delivered && self.emit($0, at: time, via: midiEmitter)
                }
            }
        }
        delivered = delivered && emit(PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: bend),
                                      at: time, via: midiEmitter)
        delivered = delivered && emit(PreviewNoteMIDI.noteOnMessage(channel: PreviewNoteMIDI.channel, note: note),
                                      at: time, via: midiEmitter)
        if delivered {
            previewEmittedNote = note
        } else {
            previewOutputRetry = setup ? .establish : .retune
        }
    }

    /// Cancels the preview's MIDI output for every non-normal ending
    /// (host note-on takeover, CC120 panic, the reset command, the
    /// non-finite watchdog): the emitted note — if any — is cleaned up
    /// exactly once at the cancellation's sample time, and the output
    /// state clears with the preview. A refused cleanup stays owed
    /// (`previewCleanupDebt`) and is re-attempted at the next cycle
    /// start, so a cancellation can never strand a note.
    private func cancelPreviewOutput(at time: AUEventSampleTime,
                                     midiEmitter: ChimeraMIDIOutputEmitter?) {
        if let note = previewEmittedNote {
            emitPreviewCleanup(note: note, at: time, via: midiEmitter)
        }
        previewOutputHz = nil
        previewOutputPhoneme = nil
        previewOutputRetry = .none
    }

    /// The cycle-start settle, run before the command drain of every
    /// render: a cleanup owed from a previous cycle is re-attempted
    /// first (nothing else may emit a note-on while the receiver still
    /// holds that note), then an undelivered preview transaction is
    /// re-attempted at the block timestamp in the shape it was refused
    /// in. With no owed state this is a no-op.
    private func settlePreviewOutput(blockTimestamp: AUEventSampleTime,
                                     midiEmitter: ChimeraMIDIOutputEmitter?) {
        if previewCleanupDebt {
            if let note = previewEmittedNote {
                if !emitPreviewCleanup(note: note, at: blockTimestamp, via: midiEmitter) {
                    return // still owed: try again next cycle
                }
            } else {
                previewCleanupDebt = false // defensive: debt without a note cannot hold
            }
        }
        switch previewOutputRetry {
        case .none:
            return
        case .establish, .retune:
            guard voice.previewActive else {
                previewOutputRetry = .none // stale: the preview ended meanwhile
                return
            }
            guard previewEmittedNote == nil else {
                previewOutputRetry = .none // defensive: never a second note-on
                return
            }
            establishPreviewOutput(at: blockTimestamp, via: midiEmitter,
                                   setup: previewOutputRetry == .establish)
        case .bendOnly:
            guard voice.previewActive, let note = previewEmittedNote,
                  let hz = previewOutputHz,
                  let (newNote, bend) = PreviewNoteMIDI.noteAndBend(forHz: hz),
                  newNote == note else {
                // The target no longer matches the held note (or the
                // preview ended): the next explicit transition
                // recomputes; never a second note-on here.
                previewOutputRetry = .none
                return
            }
            if emit(PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: bend),
                    at: blockTimestamp, via: midiEmitter) {
                previewOutputRetry = .none
            }
        }
    }

    // MARK: - ramp automation

    /// The record slot for one AU parameter address (render thread).
    private func rampRecordSlot(for address: AUParameterAddress) -> Int? {
        if address < ChimeraAudioAddress.parameterCount { return Int(address) }
        if address == ChimeraAudioAddress.pronunciation { return Self.rampRecordPronunciation }
        if address == ChimeraAudioAddress.masterGain { return Self.rampRecordMasterGain }
        return nil
    }

    /// The ramp's interpolated value at one block-relative position:
    /// `startValue` at the original start, `endValue` at the original
    /// end, linear (Double arithmetic, Float result) between, clamped to
    /// the nearer end outside. The evaluation is a pure function of the
    /// record's original span and the elapsed frames — carried blocks
    /// advance only the elapsed count — so the exact same point on the
    /// same line is produced under any block slicing.
    private func rampValue(_ ramp: ActiveRamp, at position: Int) -> Float {
        let elapsed = ramp.elapsedAtAnchor + (position - ramp.anchorPosition)
        let t = min(max(Double(elapsed) / Double(ramp.duration), 0), 1)
        return Float(Double(ramp.startValue) + (Double(ramp.endValue) - Double(ramp.startValue)) * t)
    }

    /// The ramp's remaining frames from its anchor (the distance from
    /// `anchorPosition` to the ramp's end, block-relative).
    private func rampRemaining(_ ramp: ActiveRamp) -> Int {
        ramp.duration - ramp.elapsedAtAnchor
    }

    /// The earliest pending boundary over the active ramps — an
    /// engine-parameter grid step or a ramp's end — or nil when no ramp
    /// is active.
    private func nextRampBoundary() -> Int? {
        var best = Int.max
        var any = false
        for index in rampRecords.indices where rampRecords[index].active {
            let position = rampRecords[index].nextPosition
            if position < best {
                best = position
                any = true
            }
        }
        return any ? best : nil
    }

    /// The parameter's current value at one position: the exactly
    /// interpolated value while a ramp on the address is active (so a
    /// from-current ramp chained onto one continues seamlessly), else the
    /// engine's actual value — the master gain field for the gain
    /// address, the current selection index for pronunciation.
    private func rampStartValue(for address: AUParameterAddress, at position: Int) -> Float {
        if let slot = rampRecordSlot(for: address), rampRecords[slot].active {
            return rampValue(rampRecords[slot], at: position)
        }
        if address < ChimeraAudioAddress.parameterCount {
            return chimera_get_parameter(engine, parameter(Int(address)))
        }
        if address == ChimeraAudioAddress.masterGain { return masterGain }
        if address == ChimeraAudioAddress.pronunciation { return Float(selected.rawValue) }
        return 0
    }

    /// Registers one ramp at its start position (the walk's event branch,
    /// render thread). The start value applies at exactly `position`; the
    /// record owns the address from there (a new ramp replaces any ramp
    /// already active on it). Engine parameters walk the
    /// `rampStepFrames` grid from the start; the master gain interpolates
    /// per output sample (no grid); a pronunciation ramp applies nothing
    /// at its start and is deliberately stepped — it is due only at its
    /// end, no intermediate catalog row ever applies or mirrors during
    /// the segment (a selection has no in-between rows), and its end
    /// index selects exactly at the ramp's end. Engine-parameter and
    /// master-gain ends
    /// clamp into the parameter's static range, so the whole ramp stays
    /// inside it — and the GENDER/AGE ends normalize to 0 (fixed male),
    /// so a body ramp is a constant-0 line. The pronunciation end runs
    /// the canonical automation quantization (clamp `0...98`, round half
    /// away from zero) before the record stores it: a host ramp may
    /// carry a fractional target (an automation lane sliced per buffer),
    /// and the quantized index is what waits for the ramp's end — never
    /// a silently dropped event. A non-finite end never registers.
    private func registerRamp(address: AUParameterAddress, explicitStart: AUValue, endValue: AUValue,
                              fromCurrent: Bool, duration: Int, at position: Int) {
        guard duration > 0, endValue.isFinite else { return }
        guard let slot = rampRecordSlot(for: address) else { return }
        let start: Float
        let end: Float
        if address < ChimeraAudioAddress.parameterCount {
            let index = Int(address)
            guard let clampedEnd = clampedParameterValue(index, endValue) else { return }
            end = clampedEnd
            if fromCurrent {
                start = rampStartValue(for: address, at: position)
            } else if explicitStart.isFinite, let clampedStart = clampedParameterValue(index, explicitStart) {
                start = clampedStart
            } else {
                return
            }
            setEngineParameter(index, value: start, mirror: true)
        } else if address == ChimeraAudioAddress.masterGain {
            end = min(max(endValue, ChimeraAudioAddress.masterGainMinimum),
                      ChimeraAudioAddress.masterGainMaximum)
            if fromCurrent {
                start = rampStartValue(for: address, at: position)
            } else if explicitStart.isFinite {
                start = min(max(explicitStart, ChimeraAudioAddress.masterGainMinimum),
                            ChimeraAudioAddress.masterGainMaximum)
            } else {
                return
            }
            masterGain = start
            mirrorStore(ChimeraAudioMirrorSlot.gain, start)
        } else { // pronunciation: nothing applies at the ramp's start
            guard let phoneme = Pronunciation(automationValue: endValue) else { return }
            end = Float(phoneme.rawValue)
            start = fromCurrent ? Float(selected.rawValue) : (explicitStart.isFinite ? explicitStart : end)
        }
        let endPosition = position + duration
        let nextPosition = address < ChimeraAudioAddress.parameterCount
            ? min(position + Self.rampStepFrames, endPosition)
            : endPosition
        rampRecords[slot] = ActiveRamp(active: true, address: address, startValue: start, endValue: end,
                                       duration: duration, elapsedAtAnchor: 0,
                                       anchorPosition: position, nextPosition: nextPosition)
    }

    /// Advances every active ramp due at `position`: a grid step re-applies
    /// the interpolated value to the engine and publishes it to the
    /// mirror; the ramp's end applies the end value exactly, publishes it
    /// and deactivates the record. Gain and pronunciation ramps have no
    /// grid steps — they are due only at their end.
    private func advanceRamps(to position: Int) {
        for index in rampRecords.indices {
            guard rampRecords[index].active, rampRecords[index].nextPosition <= position else { continue }
            let ramp = rampRecords[index]
            let endPosition = ramp.anchorPosition + rampRemaining(ramp)
            if position >= endPosition {
                applyRampEnd(ramp)
                rampRecords[index].active = false
            } else {
                applyRampStep(ramp, value: rampValue(ramp, at: position))
                rampRecords[index].nextPosition = min(position + Self.rampStepFrames, endPosition)
            }
        }
    }

    /// One grid step of an engine-parameter ramp: the interpolated value
    /// applies to the engine and is published to the mirror — the mirror
    /// tracks the interpolation; the engine holds each step's value until
    /// the next grid point (finer steps cannot be audible: the engine's
    /// own control loop advances every 64 samples).
    private func applyRampStep(_ ramp: ActiveRamp, value: Float) {
        setEngineParameter(Int(ramp.address), value: value, mirror: true)
    }

    /// A ramp's completion: the end value applies exactly — an engine
    /// parameter through the ordinary setter, the master gain as the
    /// scalar field, a pronunciation ramp as its end-index selection —
    /// and is published to the mirror.
    private func applyRampEnd(_ ramp: ActiveRamp) {
        if ramp.address < ChimeraAudioAddress.parameterCount {
            setEngineParameter(Int(ramp.address), value: ramp.endValue, mirror: true)
        } else if ramp.address == ChimeraAudioAddress.masterGain {
            masterGain = ramp.endValue
            mirrorStore(ChimeraAudioMirrorSlot.gain, ramp.endValue)
        } else if ramp.address == ChimeraAudioAddress.pronunciation {
            if let phoneme = Pronunciation(rawValue: UInt8(ramp.endValue)) {
                selectPhoneme(phoneme, emit: false, channel: 0,
                              midiEmitter: nil, blockTimestamp: 0, mirror: true)
            }
        }
    }

    /// Cancels the active ramp on one address — an immediate change of
    /// the same parameter from any source (feed event or queued command),
    /// or the atomic body-mix command for either of its sides. Render
    /// thread only.
    func cancelRamp(for address: AUParameterAddress) {
        if let slot = rampRecordSlot(for: address) {
            rampRecords[slot].active = false
        }
    }

    /// Block-boundary ramp bookkeeping (render thread, once per block
    /// after the walk): every ramp still running carries into the next
    /// block — the exactly interpolated value at the boundary is
    /// published to the mirror (so the mirror tracks the ramp across
    /// blocks), and the record advances its elapsed count to the
    /// boundary and re-bases its block-relative positions to the next
    /// block, its pending boundary keeping the original grid anchor. The
    /// record's original span is untouched: the value the next block
    /// starts from is exactly the line's value at the boundary — the same
    /// point of the same line the ramp would have produced without the
    /// block edge — so a ramp crossing any block slicing continues
    /// without a kink or a re-quantized endpoint, and the
    /// engine-parameter grid never re-anchors to a block boundary.
    func carryRampsAcrossBlock(frameCount: Int) {
        for index in rampRecords.indices {
            guard rampRecords[index].active else { continue }
            let ramp = rampRecords[index]
            let endPosition = ramp.anchorPosition + rampRemaining(ramp)
            guard endPosition > frameCount else {
                rampRecords[index].active = false // defensive: advanceRamps(to:) completed it
                continue
            }
            publishRampValue(ramp, value: rampValue(ramp, at: frameCount))
            rampRecords[index].elapsedAtAnchor = ramp.elapsedAtAnchor + (frameCount - ramp.anchorPosition)
            rampRecords[index].anchorPosition = 0
            rampRecords[index].nextPosition = ramp.nextPosition - frameCount
        }
    }

    /// Publishes one interpolated ramp value to the mirror — the moving
    /// accepted target while a ramp runs. A pronunciation ramp publishes
    /// nothing here: its selection moves only at the ramp's end.
    private func publishRampValue(_ ramp: ActiveRamp, value: Float) {
        if ramp.address < ChimeraAudioAddress.parameterCount {
            mirrorStore(UInt32(ramp.address), value)
        } else if ramp.address == ChimeraAudioAddress.masterGain {
            mirrorStore(ChimeraAudioMirrorSlot.gain, value)
        }
    }

    // MARK: - block rendering

    /// The 44100 direct path: exact frameCount frames, every event at its
    /// exact (floored) host offset. The walk advances through three kinds
    /// of boundary — scheduled events (the merged feed), ramp boundaries
    /// (grid steps and ramp ends), and the block end — always in offset
    /// order: the segment before a boundary renders with the values that
    /// held before it, then the boundary's ramp values apply, then its
    /// event. An active gain ramp scales each segment's samples by the
    /// exactly interpolated ramp value at that sample; the finished
    /// stream is copied out once.
    private func renderDirectBlock(_ frameCount: Int,
                                   list: UnsafePointer<AURenderEvent>?,
                                   extra: UnsafePointer<ChimeraAudioScheduledEvent>?,
                                   extraCount: Int,
                                   timestamp: AUEventSampleTime,
                                   ringTail: Int,
                                   midiEmitter: ChimeraMIDIOutputEmitter?) {
        var feed = makeFeed(frameCount: frameCount, list: list, extra: extra, extraCount: extraCount,
                            timestamp: timestamp, ringTail: ringTail)
        var cursor = 0
        while true {
            let feedNext = feed.peek()
            let rampNext = nextRampBoundary()
            var boundary = min(feedNext ?? Int.max, rampNext ?? Int.max)
            if boundary > frameCount { boundary = frameCount }
            if boundary < cursor { boundary = cursor }

            // The segment up to the boundary renders with the values that
            // held before it; an active gain ramp scales it per sample.
            if boundary > cursor {
                renderEngineSegment(blockOffset: cursor, count: boundary - cursor,
                                    cleanupTime: timestamp + AUEventSampleTime(boundary),
                                    midiEmitter: midiEmitter)
                applyOutputGainInRange(cursor..<boundary)
                cursor = boundary
            }
            // Ramp boundaries due here own the position from here on.
            advanceRamps(to: boundary)
            // The feed event due here (its offset reached) applies at the
            // boundary. Once the block's frames are rendered, everything
            // the feed still holds is consumed too — not-yet-due ring and
            // carry events carry into the next block, and clamped list
            // and node-array events apply at the block's end.
            if let next = feedNext, next <= boundary || cursor >= frameCount {
                switch feed.poll() {
                case .done:
                    break // unreachable (peek reported an item); the loop re-evaluates
                case .carry(let node):
                    carryScheduledEvent(node, by: frameCount)
                case .event(.none):
                    continue // an ignored payload (SysEx, short MIDI, ...): source consumed only
                case .event(.some(let event)):
                    applyRealtimeEvent(event, at: timestamp + AUEventSampleTime(boundary),
                                       midiEmitter: midiEmitter)
                }
            }
            if cursor >= frameCount, feed.peek() == nil {
                finishScheduleBlock(newRingHead: feed.ringHead)
                return
            }
        }
    }

    /// The resampled path; see the model documented at the top of this
    /// file. The walk advances through the same three kinds of boundary
    /// as the direct path — scheduled events (the merged feed), ramp
    /// boundaries (grid steps and ramp ends), and the block end — always
    /// in offset order. Each boundary-delimited output range renders its
    /// engine segment (to the boundary's mapped engine sample, never less
    /// than the pre-boundary outputs read) and resamples with the pair
    /// sliding through the fresh scratch, an active gain ramp scaling
    /// each host sample by the exactly interpolated ramp value at that
    /// sample; the pair and phase persist to the next block. The final
    /// lookahead — the engine frames the block-end pair needs beyond the
    /// outputs — renders after the block-end changes applied, exactly as
    /// the block's end-position events always have. Returns the number of
    /// engine frames rendered this block.
    @discardableResult
    private func renderResampledBlock(_ frameCount: Int,
                                      list: UnsafePointer<AURenderEvent>?,
                                      extra: UnsafePointer<ChimeraAudioScheduledEvent>?,
                                      extraCount: Int,
                                      timestamp: AUEventSampleTime,
                                      ringTail: Int,
                                      midiEmitter: ChimeraMIDIOutputEmitter?) -> Int64 {
        let ratio = Self.engineSampleRate / sampleRate
        let p0 = resamplePairIndex
        let phase0 = resamplePhase
        let s = phase0 + Double(frameCount) * ratio
        let sFloor = Int64(floor(s))
        let newP = p0 + sFloor
        let endN = newP + 2 // absolute engine frames that must exist after this block
        let nBase = renderedTotal // absolute index of scratch[0] for this block
        let scratchFrames = endN - nBase

        var feed = makeFeed(frameCount: frameCount, list: list, extra: extra, extraCount: extraCount,
                            timestamp: timestamp, ringTail: ringTail)
        var nCur = nBase
        var k = 0 // host outputs produced so far
        while true {
            let feedNext = feed.peek()
            let rampNext = nextRampBoundary()
            var boundary = min(feedNext ?? Int.max, rampNext ?? Int.max)
            if boundary > frameCount { boundary = frameCount }
            if boundary < k { boundary = k }

            if boundary > k {
                // Render up to the boundary's engine position: the
                // nearest engine sample of the boundary time, but never
                // less than what the pre-boundary outputs will read.
                let qLast = position(p0, phase0, ratio, boundary - 1)
                let rBoundary = Int(position(p0, phase0, ratio, boundary).rounded())
                let rNeed = Int(qLast.rounded(.down)) + 2
                var segEnd = max(nCur, Int64(rBoundary), Int64(rNeed))
                if segEnd > endN { segEnd = endN }
                renderEngineSegment(blockOffset: Int(nCur - nBase), count: Int(segEnd - nCur),
                                    cleanupTime: timestamp + AUEventSampleTime(boundary),
                                    midiEmitter: midiEmitter)
                nCur = segEnd
                resampleRange(k..<boundary, p0: p0, phase0: phase0, ratio: ratio,
                              nBase: Int(nBase), freshEnd: Int(nCur))
                k = boundary
            }
            // Ramp boundaries due here own the position from here on.
            advanceRamps(to: boundary)
            // The feed event due here (its offset reached) applies at the
            // boundary; once the block's outputs are produced, everything
            // the feed still holds is consumed too — not-yet-due ring and
            // carry events carry into the next block, and clamped list
            // and node-array events apply at the block's end.
            if let next = feedNext, next <= boundary || k >= frameCount {
                switch feed.poll() {
                case .done:
                    break // unreachable (peek reported an item); the loop re-evaluates
                case .carry(let node):
                    carryScheduledEvent(node, by: frameCount)
                case .event(.none):
                    continue // an ignored payload: source consumed only
                case .event(.some(let event)):
                    applyRealtimeEvent(event, at: timestamp + AUEventSampleTime(boundary),
                                       midiEmitter: midiEmitter)
                }
            }
            if k >= frameCount, feed.peek() == nil {
                finishScheduleBlock(newRingHead: feed.ringHead)

                // The final lookahead: the block-end pair needs both
                // samples at newP and newP + 1, rendered after the
                // block-end ramp and event changes applied (the outputs
                // themselves never read this far).
                if endN > nCur {
                    renderEngineSegment(blockOffset: Int(nCur - nBase), count: Int(endN - nCur),
                                        cleanupTime: timestamp + AUEventSampleTime(frameCount),
                                        midiEmitter: midiEmitter)
                    nCur = endN
                }

                // Advance the persistent stream state: pair index, phase,
                // and the pair refreshed from this block's last rendered
                // frames (nothing moves when the block rendered none).
                resamplePairIndex = newP
                resamplePhase = s - Double(sFloor)
                renderedTotal = endN
                if scratchFrames > 0, let scratch {
                    // The retained pair becomes (newP, newP + 1): the
                    // block's final two rendered samples, or the previous
                    // pair's upper when only one frame rendered.
                    let curIndex = Int(scratchFrames) - 1
                    let oldCur = resampleCur
                    resampleCur = scratch[curIndex]
                    resamplePrev = curIndex > 0 ? scratch[curIndex - 1] : oldCur
                }
                return scratchFrames
            }
        }
    }

    /// The absolute engine position of host output `k` of this block.
    private func position(_ p0: Int64, _ phase0: Double, _ ratio: Double, _ k: Int) -> Double {
        Double(p0) + phase0 + Double(k) * ratio
    }

    /// Produces the final mono output (gain applied) for one host range,
    /// interpolating the retained pair into the block's fresh scratch as
    /// the position advances. Reads never go below the retained pair nor
    /// past what the caller has rendered. The gain is the scalar master x
    /// amplitude, or — while a gain ramp is active over the range — the
    /// exactly interpolated ramp value at each host sample, so a gain
    /// ramp moves the output per host sample at any host rate.
    private func resampleRange(_ range: Range<Int>,
                               p0: Int64, phase0: Double, ratio: Double,
                               nBase: Int, freshEnd: Int) {
        guard let outMono, let scratch, !range.isEmpty else { return }
        let gainSlot = Self.rampRecordMasterGain
        let gainRamp: ActiveRamp? = rampRecords[gainSlot].active ? rampRecords[gainSlot] : nil
        let scalarGain = outputGain()
        var pos = Double(p0) + phase0 + Double(range.lowerBound) * ratio
        for k in range {
            let index = Int(pos.rounded(.down))
            let fraction = Float(pos - Double(index))
            // index is >= p0 (the pair's lower sample): below the fresh
            // scratch only the two retained pair samples exist.
            let lower: Float
            let upper: Float
            if index >= nBase {
                let j = index - nBase
                lower = scratch[j]
                upper = scratch[j + 1]
            } else if index == nBase - 1 {
                lower = resampleCur
                upper = scratch[0]
            } else {
                lower = resamplePrev
                upper = resampleCur
            }
            let gain = gainRamp.map { rampValue($0, at: k) * amplitude } ?? scalarGain
            outMono[k] = (lower + (upper - lower) * fraction) * gain
            pos += ratio
        }
    }

    // MARK: - engine segments

    /// Renders `count` engine frames into the scratch at `blockOffset`.
    /// A non-finite engine result keeps the engine's zeroed segment,
    /// recovers (`recoverFromNonFiniteSegment(at:midiEmitter:)` — the
    /// preview's emitted MIDI note, if any, is cleaned up exactly once at
    /// `cleanupTime`), clears the active note/preview state, and lets the
    /// block continue from silence.
    private func renderEngineSegment(blockOffset: Int, count: Int,
                                     cleanupTime: AUEventSampleTime,
                                     midiEmitter: ChimeraMIDIOutputEmitter?) {
        guard count > 0, let engine, let scratch else { return }
        if chimera_render(engine, scratch + blockOffset, UInt32(count)) == CHIMERA_ERR_NONFINITE {
            recoverFromNonFiniteSegment(at: cleanupTime, midiEmitter: midiEmitter)
        }
    }

    /// The non-finite watchdog's recovery: the engine is reset (kept
    /// zeroes — the stream breaks), every note and the preview clear, the
    /// amplitude returns to unity, and the preview's emitted MIDI note —
    /// if any — is cleaned up exactly once at the segment's sample time so
    /// the receiver never holds a note the local audio dropped. A refused
    /// cleanup stays owed and is re-attempted at the next cycle start.
    /// Internal (not private) so the watchdog recovery is testable; call
    /// only on the render thread (or under the AU lifecycle's
    /// no-concurrent-render contract).
    func recoverFromNonFiniteSegment(at time: AUEventSampleTime,
                                     midiEmitter: ChimeraMIDIOutputEmitter?) {
        if let engine { chimera_reset(engine) }
        cancelPreviewOutput(at: time, midiEmitter: midiEmitter)
        voice.clearAllNotes()
        voice.previewActive = false
        voice.audibleIdentity = nil
        amplitude = 1
    }

    // MARK: - output writing

    /// Substitutes preallocated owned mono planes for null `mData` output
    /// buffers (the host's "give me a buffer" case), updating the list's
    /// pointers and byte sizes in place. Only single-channel (plane)
    /// buffers can borrow one; a null-data buffer of any other shape stays
    /// null and is skipped by the writer.
    private func substituteOwnedBuffers(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int) {
        for index in 0..<buffers.count where buffers[index].mData == nil && buffers[index].mNumberChannels == 1 {
            let owned: UnsafeMutablePointer<Float>?
            switch index {
            case 0: owned = ownedL
            case 1: owned = ownedR
            default: owned = ownedL // a third+ plane mirrors the left one
            }
            guard let owned else { continue }
            buffers[index].mData = UnsafeMutableRawPointer(owned)
            buffers[index].mDataByteSize = UInt32(frameCount) * UInt32(MemoryLayout<Float>.stride)
        }
    }

    /// Copies the finished mono stream (post-gain) into every available
    /// output buffer as dual-mono across the buffer's channels, writing
    /// only the frames that fit and zeroing a too-small buffer's tail.
    private func writeOut(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, source: UnsafePointer<Float>) {
        for index in 0..<buffers.count {
            guard let data = buffers[index].mData else { continue }
            let channels = Int(buffers[index].mNumberChannels)
            guard channels > 0 else { continue }
            let destination = data.assumingMemoryBound(to: Float.self)
            let capacity = Int(buffers[index].mDataByteSize) / MemoryLayout<Float>.stride
            let frames = min(frameCount, capacity / channels)
            if channels == 1 {
                for f in 0..<frames { destination[f] = source[f] }
            } else {
                for f in 0..<frames {
                    let sample = source[f]
                    for c in 0..<channels { destination[f * channels + c] = sample }
                }
            }
            if frames < frameCount {
                let fill = min(capacity, frameCount * channels)
                memset(destination + frames * channels, 0, (fill - frames * channels) * MemoryLayout<Float>.stride)
            }
        }
    }

    /// Zeroes whatever an unallocated render can write (defensive
    /// silence; the caller reports `kAudioUnitErr_Uninitialized`).
    private func zeroAvailableBuffers(_ output: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        for index in 0..<buffers.count {
            guard let data = buffers[index].mData, buffers[index].mNumberChannels > 0 else { continue }
            let channels = Int(buffers[index].mNumberChannels)
            let capacity = Int(buffers[index].mDataByteSize) / MemoryLayout<Float>.stride
            let fill = min(capacity, frameCount * channels)
            if fill > 0 {
                memset(data, 0, fill * MemoryLayout<Float>.stride)
            }
        }
    }

    // MARK: - small helpers

    /// The gain applied after resampling: master gain x per-voice
    /// amplitude.
    private func outputGain() -> Float {
        masterGain * amplitude
    }

    /// Gain applied in place over a direct-path range of the scratch: the
    /// scalar master x amplitude, or — while a gain ramp is active over
    /// the range — the exactly interpolated ramp value at each sample
    /// (the walk's boundaries never let a range straddle a ramp's start
    /// or end), so a gain ramp moves the 44100 output per sample exactly.
    private func applyOutputGainInRange(_ range: Range<Int>) {
        guard let scratch, !range.isEmpty else { return }
        let gainSlot = Self.rampRecordMasterGain
        if rampRecords[gainSlot].active {
            let ramp = rampRecords[gainSlot]
            for i in range {
                scratch[i] *= rampValue(ramp, at: i) * amplitude
            }
            return
        }
        let gain = outputGain()
        guard gain != 1 else { return }
        for i in range {
            scratch[i] *= gain
        }
    }

    /// Note number to fundamental: 440 Hz x 2^((n - 69) / 12).
    static func noteHz(_ note: UInt8) -> Double {
        440.0 * pow(2.0, (Double(note) - 69.0) / 12.0)
    }

    /// Pitch-bend factor for a raw 14-bit value: +/-2 semitones around
    /// center 8192.
    static func bendFactor(_ raw: UInt16) -> Double {
        pow(2.0, (Double(raw) - 8192.0) * (2.0 / 12.0) / 8192.0)
    }

    /// Any pitch the voice may use, clamped into the engine's accepted
    /// range (the highest notes reach past `CH_PITCH_MAX` and clamp to
    /// it).
    private func clampedPitch(_ hz: Double) -> Float {
        Float(min(max(hz, 1.0), Double(Self.pitchMaximum)))
    }
}
