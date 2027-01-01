# mini-chimera-nrpn-poc

> [!NOTE]
>
> This document is maintained by humans.

This is a repository for experimenting with the idea of using standard MIDI to
communicate with speech synthesizers. [^1]

This repository also includes code for an Audio Unit plugin that wraps the
speech synthesizer. It does deviate somewhat from the experimentation, as it
primarily relies on AU parameters rather than standard MIDI. Nevertheless, it
can still handle MIDI events the way the experimentation expects. A
demonstration for this plugin can be found here:
https://twitter.com/umajxo/status/2138613432681123934

No warranties of any kind are provided for this project. You are free to open
issues and submit pull requests, but please don't expect the maintainer(s) to
respond in a timely manner. Please follow [§Contributing](#contributing) if you
wish to contribute.

No binaries are distributed with this repository. If you are interested in using
the results of this experimentation, please build them yourself. Please
understand that this project exists only to “experiment with using standard MIDI
to communicate with speech synthesizers”, while on the other hand, “creating a
high-quality speech synthesizer” is not a goal, nor is “building a good
interface for the synthesis engine we happen to use”.

[^1]: https://twitter.com/umajxo/status/2134963839980708191

## Experimentation Conclusions

MIDI indeed is not a good fit for speech synthesizers. Apart from those most
primitive ones, speech synthesis usually requires context beyond the current
note that is being played (e.g., surrounding phonemes), while with MIDI, when
you receive a note-on message, you typically have no information surrounding it.

Phoneme alignment is also awkward in this scheme. Sometimes, the start of a
phoneme needs to be placed before the note it belongs to, to make the sound more
natural.

Verdict: Not unfun, but not particularly practical either.

## Decisions

### How to exchange pronunciations

I have considered multiple approaches and settled on NRPN:

- ~~SysEx~~
  - This would be my preferred approach if I had a Manufacturer ID, as it would
    let me standardize how speech synthesizers are communicated with.
  - contra: I would be required to buy a $240 Manufacturer ID just for this
    hobby project. (IIUC, `0x7D` doesn't allow me to publish this project, even
    if it is purely a hobby project.) Besides, even if I were able to pay for
    it, apparently[^2] I would have to register a company first…?
  - contra: Most DAWs simply don't support them at all.
  - contra: If playback isn't started when a SysEx message is sent, the device
    may miss the information for the current note.
- ~~Meta Events~~
  - contra: Devices just don't receive them.
- NRPN
  - contra: Many DAWs don't support NRPN natively.
  - contra: Complicated if you also need the Data Entry (CC 6/38) controllers
    for other purposes.
  - contra: If playback isn't started when a NRPN message is sent, the device
    may miss the information for the current note.
- Regular MIDI CCs
  - I now actually consider this the second-best approach among those I have
    considered (behind only SysEx, which could be standardized). It is NRPN but
    better: no Data Entry sharing conflicts and no playback timing issues.
    However, since I have nearly concluded this experimentation and currently
    lack the will to expand it further, I am sticking with NRPN for now.

[^2]: The “Company” field is mandatory on the “MIDI SysEx ID Application Form”
    at https://midi.org/sysex-only-app.

#### Pronunciation Exchange Format

| #    | CC       | Value      | Purpose                 |
| ---- | -------- | ---------- | ----------------------- |
| 1    | 99       | 0          | `speech-synth-nrpn-poc` |
| 2    | 98       | 0          | `set-pronunciation`     |
| 3    | 6        | …          | `dict = …`              |
| 3    | 38       | …          | `phoneme = …`           |
| 7, 8 | 101, 100 | 0x7F, 0x7F | RPN Null                |

### Which speech synthesizer engine to use

I chose [CHIMERA] as the synthesis engine for this proof of concept.
Specifically, I decided to import the code from [fm-1-chimera-vocal], “A FM-1
port of the Chimera Vocal Synth”, because I believe it is a stripped-down
version of the original that omits many features this project does not need,
which should make it easier to integrate.

[CHIMERA]: https://github.com/jamesondh/chimera-vocal-synth
[fm-1-chimera-vocal]: https://github.com/shan-sherif/fm-1-chimera-vocal

## Contributing

This project is driven by vibe-coding. Nevertheless, if you want to contribute,
please follow the rules below:

- Interact with the project yourself, not by agent.
- Disclose what tools you used and how:
  - If you wrote the code mostly yourself, with non-trivial assistance from an
    AI tool (e.g., beyond autocomplete and debugging), we require an
    `Assisted-by: <model-info>` line in the commit messages and PR description.
  - If the code was primarily generated by an AI tool, we require either a
    `Co-Authored-By: <model-info>` line in the commit messages and PR
    description, or, even better, letting the AI tool be the primary author of
    the commits. If you opt for the latter approach, you may add your own name
    with `Co-Authored-By` if you wish.
  - `<model-info>` follows the format `<harness> / <model> (EXTRA INFO)`.
    - Keep `<model>` specific: for example, write `DeepSeek-V4.1-Flash-1214`
      instead of `DeepSeek-V4.1-Flash`, `DeepSeek-V4.1`, or `DeepSeek`.
    - `(EXTRA INFO)` is optional.

### Human-Maintained Documentation

Human-maintained documentation always takes precedence. Note that content in
human-maintained files is not necessarily fully written by hand: it may be
polished by AI, or generated by AI and then reviewed and approved by humans.

Human-maintained documentation files include:

- `$REPO_ROOT/README.md` (This file itself)
- `$REPO_ROOT/LICENSE`
- `$REPO_ROOT/AGENTS.md`
- `$REPO_ROOT/docs/**/*`
