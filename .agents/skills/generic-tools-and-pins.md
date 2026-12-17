# Skill (generic): admit a tool or dependency

**Use it** before any new tool or dependency is used. The binding rules are in
[AGENTS.md](../../AGENTS.md#security-audit) and
[agent-rules-generic.md](../../agent-docs/agent-rules-generic.md#tool-admission-and-the-ledger).
Every tool and key dependency in use has a row in the tool ledger.

## A new tool or dependency

In this order, and stop at the first step that fails.

1. **Auditable?** Unless explicitly approved by the principal (for example, a closed
   toolchain or an explicitly waived binary), use only auditable tools and dependencies.
2. **Licence.** Read the project's own `LICENSE` — never its code first
   ([AGENTS.md](../../AGENTS.md#licensing)). Permissive: free to use with attribution. Weak
   copyleft: [generic-third-party-code.md](generic-third-party-code.md). Copyleft tool: usable
   only if it cannot infect the project with its license (run from outside the repository, no
   code copied in). None stated: ask the principal.
3. **Security-audit exemption check** ([AGENTS.md](../../AGENTS.md#security-audit)):
   - **Exempt:** widely adopted, thoroughly community-vetted tools and dependencies, using a
     version released **at least 3 months ago**.
   - **Never exempt:** **all AI-related and AI-native projects** (even if widely adopted)
     and **all projects in the FM-1 CFW ecosystem**.
   - If exempt, still check integrity (lockfile/hashes) and known vulnerability advisories,
     then skip to step 6. If not exempt, complete steps 4 and 5 before building or running.
4. **Integrity.** Pin an exact commit, version, or digest. Build from source with the
   lockfile honoured. A download needs a hash from the publisher, and preferably a second,
   independent hash.
5. **Security audit (before build or execution).** Audit what runs at build time — build
   scripts (`build.rs`), proc-macros, install hooks — and what runs with developer
   privileges, and check dependencies against known vulnerability advisories. **Nothing is
   built or run before this step finishes.**
6. **Behaviour & containment.** Run its test suite (recording counts; for an emulator, also
   hardware measurements and what has *not* been compared against the real device), and
   record what it touches on the host (network, sound, MIDI, files, privileges) and how to
   run it with minimal host access.
7. **Record.** Add a row in the tool ledger with version/pin, source, license, integrity and
   audit/exemption status, and date. A tool without a row is not used.

## How a review for malicious code is done

Read-only: nothing built, nothing run, no network; every claim with `file:line`.

1. **Integrity, for everything.** Each archive's SHA-256 against the lockfile's checksum; each
   extracted source against its archive; crates.io's index record against the lockfile; is any
   version yanked; the vendored checkout at its commit, clean, `git fsck` silent, no tracked
   binary.
2. **What runs at build time, read in full.** Every build script, and every proc-macro that
   was compiled (the `*.dylib` under `target/` say which).
3. **Everything else, swept.** Network, processes, file writes, secrets, persistence, dynamic
   loading, hidden payloads — and every hit read where it stands. Test code, and code for
   other platforms, is not the program: say so when clearing them.
4. **What touches the machine, read in full:** sound, MIDI, window, file dialog.
5. **The program's own code:** every sink (socket, process, write) enumerated; every `unsafe`
   inventoried; untrusted input followed to where it is indexed.
6. **Written down:** what was read, what was not, what is out of scope, and what cannot be
   reviewed at all.
