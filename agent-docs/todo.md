# TODO and FIXME

Entries are marked **Principal** when raised by the principal and **Agent** when proposed by
an agent. Completed entries should be removed rather than retained as a second history of the
implementation.

## FIXME

- **Principal — AU replay loses the first A of a repeated selection sequence.** With the
  recording `A → A → B → B → C → C`, replay from initial pronunciation `D` produces
  `D → A → B → B → C → C` instead of starting with A. The cause is not diagnosed. The
  reproduction and the distinction from the standalone's fixed replay bug are recorded in
  [`handoffs/current.md`](handoffs/current.md#outstanding-bug-confirmed-by-the-principal).

## TODO

- **Principal — Support genuinely different anatomical structures.** Add real structures such
  as female and child voices, with appropriate anatomy, calibrated phoneme tables, default
  pitch, and generated acoustic topology. The removed female/child structures were pseudo
  alternatives from the FM-1 port: they reused the male full-physics topology rather than
  representing complete, distinct anatomies.
- **Principal — Restore body-mix interaction when real structures exist.** The shared X–Y pad
  and gender/age readouts are intentionally disabled and fixed at Male/Adult for now. Their
  interaction code is preserved for re-enablement once the pseudo structures have genuine
  replacements.
- **Agent — Investigate lookahead-dependent phoneme sequencing.** The current causal online
  model deliberately cannot reproduce exact inter-vowel ramp sizing, Klatt timing,
  consonant-cluster fitting, or whole-syllable planning without future context. The design
  boundary and possible upstream references are in
  [`phoneme-sequencing.md`](phoneme-sequencing.md).
- **Agent — Add shared-UI interaction regression coverage.** Cover the disabled X–Y pad and
  readouts now, and their capture, editing, and gesture behavior when body mixing returns.
- **Agent — Run installed-component `auval` validation.** The component build and host-level
  checks do not replace validation of an installed component. Interactive Logic Pro use has
  already exercised the component and exposed host-integration bugs; this item is only about
  the separate `auval` check described in [`audio-unit.md`](audio-unit.md#build-and-run).
