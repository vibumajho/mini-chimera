# MIDI output, parameter automation, and preview recording

## Transport and loop prevention

The standalone's opt-in virtual-MIDI feature creates both a CoreMIDI destination for input and a
CoreMIDI source for output in one client. Both names are process-unique. The feature remains off by
default; disabling it disposes both endpoints after any required preview-note cleanup. The Audio
Unit does not create a CoreMIDI endpoint. Property `47` advertises one output stream and property
`63` delivers MIDI-1.0 UMP event lists to the host. The host protocol properties accept MIDI 1.0 or
2.0; the AU keeps its own protocol at MIDI 1.0 and relies on the documented host-side conversion.

All output described here uses MIDI channel 1. It is driven by user-originated standalone control
changes and by actual preview ownership transitions. Incoming MIDI is never echoed: in particular,
playing recorded automation or preview notes back into the standalone does not re-emit it. If a DAW
routes the standalone source back to its destination, the currently active emitted preview note is
the one exception: its matching channel-1 note-on/off is treated as returned preview output rather
than a new performance, preventing the cleanup note-off from silencing the held preview. This guard
ends with the preview, so subsequent recorded playback is not filtered. While that preview is
active, a genuine performance of the same channel-1 note is indistinguishable and also remains
preview-owned; other notes and channels retain normal takeover behavior.

Pronunciation alone uses NRPN. Its dictionary-based CC6/CC38 exchange is unchanged and remains
specified in [`pronunciation-protocol.md`](pronunciation-protocol.md). Explicit UI selections in
both hosts emit that exchange, and every full preview establishment first emits a snapshot of the
preview's current phoneme. The snapshot makes a recording self-contained even when that phoneme was
selected before record-arm, and is not repeated for quiet cycles or note-preserving retunes.
Incoming selections are applied without output.

## Logic Pro AU recording

Recording AU parameter automation on the AU's own track is independent of MIDI note recording. On
Logic Pro 11 or later, record generated notes through a receiving software-instrument track as
described in Apple's
[internal MIDI routing guide](https://support.apple.com/guide/logicpro/route-midi-internally-software-instrument-lgcp1efa7c4d/mac):

1. Keep Mini Chimera on the sending instrument track.
2. Select another software-instrument track as the receiving track.
3. In the receiving track's Track Inspector, choose **Internal MIDI In → Instrument Output →** the
   Mini Chimera track.
4. Choose **Internal MIDI In only** in the Record menu when the keyboard's direct input should not
   also be captured.
5. Record-enable the receiving track, start recording, and use Mini Chimera's preview control.

## Standalone parameter automation

Each user-originated, accepted standalone engine-parameter change emits one Control Change message.
The mapping is fixed by engine parameter index; it does not include pronunciation or master gain,
neither of which is a standalone engine-parameter control.

| Engine index | CC | Parameter | Engine index | CC | Parameter |
| ---: | ---: | --- | ---: | ---: | --- |
| 0 | 20 | Gender | 15 | 105 | Tongue Tip X |
| 1 | 21 | Age | 16 | 106 | Tongue Tip Y |
| 2 | 22 | Glide | 17 | 107 | Tongue Tip Curl |
| 3 | 23 | Pressure | 18 | 108 | Tongue Root |
| 4 | 24 | Breathiness | 19 | 109 | Lip Aperture |
| 5 | 25 | Tension | 20 | 110 | Lip Protrusion |
| 6 | 26 | Fry | 21 | 111 | Lip Width |
| 7 | 27 | Roughness | 22 | 112 | Labiodental |
| 8 | 28 | Vibrato Depth | 23 | 113 | Velum |
| 9 | 29 | Vibrato Rate | 24 | 114 | Larynx |
| 10 | 30 | Drift | 25 | 115 | Epilarynx |
| 11 | 31 | Brightness | 26 | 116 | Ventricular |
| 12 | 102 | Jaw | 27 | 117 | Lateral |
| 13 | 103 | Tongue Body X | 28 | 118 | Dorsum |
| 14 | 104 | Tongue Body Y |  |  |  |

The MIDI Association's
[MIDI 1.0 Control Change table](https://midi.org/midi-1-0-control-change-messages) lists both CC
ranges as **Undefined**, making them available for this device-specific mapping. No assigned CC is
an LSB companion, an RPN/NRPN selector, a channel-mode message, or one of the standalone's existing
sustain/panic controllers.

For a parameter with engine range `minimum...maximum`, output and input use the full 7-bit CC range:

```text
cc     = clamp(round((value - minimum) / (maximum - minimum) * 127), 0, 127)
value  = minimum + (cc / 127) * (maximum - minimum)
```

The standalone emits only when the accepted, clamped value actually changes. Gender and Age are
fixed at zero in the current engine, so their CC20/CC21 assignments remain reserved for future
body-mix support but produce no accepted change. The shared XY pad and readouts are disabled.
Incoming mapped CC messages apply the decoded value to the same engine and UI mirror without
passing through the user-originated output callbacks.

## Preview notes and microtonal pitch

Both the standalone and Audio Unit emit preview notes for recording. Every full preview
establishment sends the phoneme snapshot, then the pitch bend before the note-on so the receiver
never starts at an unbent pitch:

| Order | Message | Value |
| ---: | --- | --- |
| 1 | CC99 (NRPN MSB) | 0 |
| 2 | CC98 (NRPN LSB) | 0 |
| 3 | CC6 | pronunciation dictionary |
| 4 | CC38 | pronunciation value |
| 5 | CC101 (RPN Null MSB) | 127 |
| 6 | CC100 (RPN Null LSB) | 127 |
| 7 | Pitch Bend | computed 14-bit value |
| 8 | Note On | computed note, velocity 127 |

No explicit Pitch Bend Sensitivity messages are emitted; playback uses the receivers' existing
±2-semitone interpretation. The standalone keeps a recording gap between the bend and note-on so
Logic cannot record note-on before its bend. The AU uses the actual transition's sample offset for
all three phases and does not delay its render thread.

## Design correction: repeated Pitch Bend Sensitivity RPN

An earlier proposal configured Pitch Bend Sensitivity at every preview start. That was an
implementation oversight, not a necessary protocol feature: the receivers already use ±2 semitones.
The repeated `CC6=2` / `CC38=0` messages also shared Data Entry controllers with pronunciation
NRPN, whose dictionary uses CC6. This created an avoidable collision and ordering hazard in the same
recording stream and was removed. Reintroducing sensitivity configuration requires an explicit
principal decision and host-level verification that pronunciation and pitch survive both recording
and replay. No such configuration is part of the current protocol.

For the accepted, clamped frequency `hz`:

```text
midi = 69 + 12 * log2(hz / 440)
note = clamp(round(midi), 0, 127)
bend = round(8192 + (midi - note) * 4096)
```

A conversion is representable only when `bend` is within `0...16383`; output is withheld otherwise
rather than clamped to a wrong pitch. This is the existing receivers' ±2-semitone bend
interpretation. Fourteen-bit bend resolution is approximately 0.0244 cents per step, with at most
approximately 0.0122 cents of rounding error. The output does not claim precision beyond that MIDI
representation.

Changing pitch during an active preview updates the bend. If the nearest note changes, output ends
the old note before starting the new one with its corrected bend. Entering or leaving the
representable range during a preview similarly starts or cleans up output without affecting local
audio.

A normal release sends Note Off for the active output note and then restores pitch bend to center.
MIDI takeover, panic, reset/non-finite recovery, replacement by another preview, standalone disable,
and teardown perform the same cleanup exactly once when they own an emitted note. A stale preview
release after MIDI takeover emits nothing. Disabling standalone virtual MIDI sends cleanup before
disposing the source. Enabling it during an already-sounding local preview does not invent a
retroactive note-on; the next preview start emits the complete setup sequence.

With ±2 semitones and MIDI notes `0...127`, frequencies below `440 * 2^(-71/12)` (about 7.28 Hz)
have no standards-correct note-plus-bend representation. The engine's local preview still supports
those frequencies, but output is withheld rather than recording a wrong pitch.

The canonical standalone mapping and output planners are in
[`gui/src/virtual_midi.c`](../gui/src/virtual_midi.c), with CoreMIDI endpoint lifecycle confined to
[`gui/src/virtual_midi_coremidi.c`](../gui/src/virtual_midi_coremidi.c). The AU's matching preview
encoder is
[`PreviewNoteMIDI.swift`](../SwiftPackages/MiniChimera/Sources/ChimeraCore/PreviewNoteMIDI.swift),
and its render-thread ownership/refusal state machine is in
[`RenderKernel.swift`](../SwiftPackages/MiniChimera/Sources/ChimeraAudio/RenderKernel.swift).
