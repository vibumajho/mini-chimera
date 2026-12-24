# Pronunciation catalog and MIDI exchange

## Canonical catalog, identity, and labels

The canonical 99-entry inventory is `CH_CATALOG` in
[`engine/src/chimera.c`](../engine/src/chimera.c). It contains every calibrated
consonant and vowel row plus every composite form the resolver expands, including
both simple/component and composite forms. The public read-only API is declared in
[`engine/include/chimera.h`](../engine/include/chimera.h). Engine scenario
`catalog99` checks the entry set against the actual synthesis and expansion tables;
`play99` starts and renders every entry.

Rows 0...38 retain the base-ARPAbet catalog order. Rows 39...98 are the IPA-only
entries. Each row has:

- canonical Unicode IPA, accepted directly by the engine;
- printable-ASCII X-SAMPA, used by the shared raylib UI without loading a font;
- an optional base-ARPAbet label;
- a unique, nonzero signed canonical ID used for AU/internal identity; and
- separate dictionary-local NRPN values.

The Swift mirror is `Pronunciation` in
[`SwiftPackages/MiniChimera/Sources/ChimeraCore/Pronunciation.swift`](../SwiftPackages/MiniChimera/Sources/ChimeraCore/Pronunciation.swift).
Its contiguous `rawValue` is the AU index, while `id` is the canonical signed ID.
`ipaValue` and `arpabetValue` are separate wire values. AU render allocation
cross-checks every Swift row against the C API, including both reverse mappings and
engine validity. AU native value labels are `IPA (X-SAMPA)` through
`Pronunciation.valueLabel`.

IPA numbers come from the
[International Phonetic Association's number chart](https://www.internationalphoneticassociation.org/sites/default/files/IPA_Number_chart_(C)2005.pdf).
X-SAMPA spellings follow John C. Wells's
[Computer-coding the IPA: a proposed extension of SAMPA](https://www.phon.ucl.ac.uk/home/sampa/x-sampa.htm).
The exact mappings have one canonical implementation in `CH_CATALOG`; they are not
duplicated here. Positive canonical IDs use IPA numbers. Diphthongs use -1...-5,
unnumbered rhotic `ɝ` uses -6, and affricates use -101...-109. These canonical IDs
are not NRPN payload values.

The shared UI's dictionary descriptors are in [`gui/src/ui.zig`](../gui/src/ui.zig).
The IPA dictionary displays all 99 rows as X-SAMPA. The ARPAbet dictionary displays
the 39 base-ARPAbet rows with X-SAMPA secondary. Dictionary selection is above the
manner-category filter, not one of its values. Both dictionaries send canonical IPA
and a canonical catalog index to the host.

## NRPN pronunciation exchange

CC6 selects the dictionary and CC38 carries its 7-bit, dictionary-local phoneme
value. The signed-14-bit experiment was reverted and is not part of the protocol.

One canonical encoder emission is:

| Order | Controller | Value | Meaning |
| --- | --- | --- | --- |
| 1 | 99 | 0 | NRPN MSB: select pronunciation parameter 0/0 |
| 2 | 98 | 0 | NRPN LSB: select pronunciation parameter 0/0 |
| 3 | 6 | dictionary ID | Select IPA (127) or ARPAbet (76) |
| 4 | 38 | phoneme value | Apply the dictionary-local value here |
| 5 | 101 | 127 | RPN Null MSB: deselect after application |
| 6 | 100 | 127 | RPN Null LSB: complete deselection |

The dictionaries are:

| Dictionary | CC6 | CC38 payload |
| --- | --- | --- |
| IPA | 127 | Canonical catalog index + 1: `1...99`, covering all 99 entries; 0 is unused and is not a phoneme |
| ARPAbet | 76 | Original case-sensitive one-letter byte for catalog rows 0...38 |

A decoder applies a valid pronunciation at CC38. RPN Null is **not** a message
terminator and is not required: it only deselects the active NRPN after both 127
halves arrive, in either order. This permits a valid stream to end immediately after
CC38.

CC6 is required before the first CC38 under a selection and persists for repeated
CC38 messages. A newer CC6 replaces the stored dictionary even if it is unknown.
An unknown dictionary/value pair makes no pronunciation change and leaves the
selection and current dictionary in place. A fresh NRPN selection clears the stored
dictionary and stale Null halves; a foreign NRPN/RPN selection deselects. Each MIDI
channel has independent decoder state.

The canonical Swift implementation is
[`SwiftPackages/MiniChimera/Sources/ChimeraCore/NRPN.swift`](../SwiftPackages/MiniChimera/Sources/ChimeraCore/NRPN.swift).
The standalone's matching C decoder is
[`gui/src/virtual_midi.c`](../gui/src/virtual_midi.c). Their scenario tests cover
both dictionaries, shifted IPA values and the unused zero payload, repeated CC38,
unknown dictionary/value pairs, all channels, stale selection state, and application
without RPN Null.

The root `README.md` is human-maintained. Its original ARPAbet dictionary and
one-letter exchange remain valid; it does not yet document the added IPA dictionary
(127).
