# Agent rules — generic

An extension of [AGENTS.md](../AGENTS.md); read both together. `AGENTS.md` is exclusively
maintained by the principal and holds the top-level rules: delegation, never acting on the
principal's behalf, documentation ownership (the human-maintained files are listed in its
`README.md`), git commit identity, licensing and security auditing. Human-maintained
documentation always takes precedence over everything under `agent-docs/` and `.agents/skills/`.

The rules here hold in any project; this project's own are in
[agent-rules-project.md](agent-rules-project.md). **Rules extended by agents are added and
changed in these two files, never in `AGENTS.md`.** Binding rules come first; the agent
readings that interpret them are kept apart in [Reading of the rules](#reading-of-the-rules),
so that the principal can confirm or correct each one.

## The principal's words

### Identities, names, and codes/numbers are decided by the principal

Before choosing, assigning, or changing an identity (for example, a Manufacturer ID or a name) or a
code/number (for example, a protocol dictionary, controller, sentinel, or parameter value), ask the
principal. Do not make these decisions unilaterally, even when a default or precedent seems obvious.

### A contradiction in the principal's words is reported, never resolved alone

When the principal's instructions contradict each other, within one message or across messages,
do not pick an interpretation and act on it: report the contradiction, ask the principal to
clarify, and wait for the answer before any action that depends on it. Work that does not
depend on it may continue.

One exception: when the principal has explicitly said that they are unavailable at that moment,
proceed on the interpretation the report names, and state the contradiction prominently in the
report — what contradicted what, and which reading was followed. If the principal returns while
the work is under way, report it to them at once.

## Documentation has one canonical home per fact

- Write each fact, current state, lifecycle status, hash and verification result in exactly one
  canonical place. Everywhere else, link to it; do not duplicate it in prose, tables, comments or
  skills. If no existing page is a natural owner, create a focused page rather than copying the
  fact.
- Skills contain reusable procedures and knowledge only, never current state, active-pin lists,
  current lifecycle counts, physical outcomes or current verification counts.
- Handoffs and their archives are immutable snapshots, not places to update current state. Never
  edit an archive to keep it current.
- **Third-party notices take precedence over the one-canonical-home rule.** A folder's
  `NOTICE.md` is self-contained: it records all third-party material for that folder, even where
  a related fact also appears elsewhere, and is never stripped down to a link to the root notice.
  The root notice indexes the folder notices and records only material without a folder notice;
  it does not repeat their contents, and its index rows are the only place it refers to one.

## Shell

### `rm` with expanded paths

When removing something, write the path out in full. No variable, no `~`, no shortcut: what a
command removes must be visible in the command itself.

## Delegation

### The subagent skills are required reading

Before **any** subagent delegation — coding, reviews, inventories, tests, follow-ups, resumed
sessions — and before choosing models or changing fan-out, the main agent must read
[generic-subagents.md](../.agents/skills/generic-subagents.md), the project's own subagent
skill and every applicable local subagent skill,
`$REPO_ROOT/.agents/skills/generic-subagents-local-*.md` when present. Their
routing, concurrency limits, licence boundaries and low-level-code restrictions are binding: a
model the harness offers is not thereby eligible. Local skills are machine-specific guidance:
never hard-code one machine's local skill name into a portable rule or procedure.

## Tests

Before running, writing or delegating tests, read
[generic-testing.md](../.agents/skills/generic-testing.md) and the project's own testing skill,
and follow their runner and fan-out procedure.

### Test time is a requirement

Optimizing test time matters: a test too slow to run routinely stops being an effective safety
check.

- The default budget is **20 seconds of execution per scenario**, excluding a shared build
  completed once before the test fan-out. An agent sets and enforces that timeout; a guess that a
  test should be quick is not a timeout. **Twenty seconds is a ceiling, not a target or a
  definition of a good duration.** A result below it still needs investigation whenever the time
  is disproportionate to the work, unexpectedly regresses, or does not make sense. Record the
  explanation and the evidence.
- On an overrun, stop and optimize the scenario or its fan-out. If the code that needs the
  optimization is outside the agent's assigned scope, report the measured overrun and the hot
  spot to the main agent instead of editing outside that scope or silently accepting the delay;
  the main agent coordinates the optimization.
- A test that remains long after optimization is marked **`LONG TEST`** in the recipe and its
  procedure, with its measured time, an explicit execution budget, and the reason it cannot
  reasonably be shortened. A long mark is an exception, not a way to avoid optimizing. Split an
  independent strict or exhaustive case out of the default suite rather than making every run
  pay for it.

### Independent tests run in parallel

Running independent tests serially — `test-foo`, then `test-bar` — is forbidden. Run them through
the tool's parallel calls, background jobs, or a project runner that reports every result and
fails if any branch fails.

Build shared artifacts once, then fan out only tests that neither mutate those artifacts nor
share mutable state. A runner must isolate each branch's working files and enforce each branch's
timeout. The default worker formula is `max(1, CPU count - 2)`: use the machine without starving
the host, with no arbitrary upper cap. Use a lower cap only for a measured resource constraint,
never as a hard-coded record of one machine's size. Tests that genuinely share mutable state, a
window, audio or a physical unit are not independent: document why they are serialized. Never
parallelize physical-device operations.

Report wall-clock time as well as per-scenario time, so that parallel speedups and regressions
are visible.

### Larger check groups use free subagents

When several independent checks, inventories or validation runs are needed, give the group a
brief list and delegate its execution to the free subagent tier named in the local subagent
skill, rather than running a series of checks manually. A single focused command may stay local.
Each delegated group keeps a bounded brief, per-scenario timeouts and the licence boundary;
physical-unit work stays serial. The main agent reviews the report and the primary evidence
rather than treating a subagent's say-so as proof.

### Always-run checks are recipe prerequisites

A check that must pass before the same kind of operation every time belongs in a runner recipe
as a prerequisite — or inside the tool that performs the operation — not in a manual checklist or
a repeated command in the operation's body. Do not manually repeat an equivalent preflight the
recipe already owns. Separate state-changing preparation from read-only preflight, so that a
repeated operation re-runs the checks but never the mutation.

## Structural data

### Structural data is written by a validating tool

Never create or manually edit structural data with a text editor or ad-hoc text replacement:
JSON, JSONC, TOML, YAML, lockfiles, manifests, registries, acceptance records, and other data
whose fields are derived from files, hashes, sizes, counts, lifecycle or several sources. Create
or change it through the tool that owns that structure. Tool-generated output is allowed; manual
post-processing of that output is not.

### Validation lives in the writing tool

The tool that writes structural data loads and validates the whole object before writing, writes
canonical deterministic bytes (atomically where practical), re-reads and validates the result,
and proves its refusals in its own selftest. A read-only checker may also exist, but it must not
become a second hand-maintained rule set. Always-run tool selftests belong in the project's
check recipe.

Existing hand-authored static manifests and archived evidence are snapshots: do not mass-migrate
them, and do not claim they were tool-generated. These rules apply when a structural file is
created or changed; read-only validation of historical files is allowed without rewriting them.

## Commits

- Never create a git commit automatically, and never ask the principal to commit or for
  permission to. The principal alone decides whether and when to request one; otherwise leave
  changes uncommitted — at milestones, at the end of a session, after tests, before a handoff.
  This binds the main agent and subagents in every branch and worktree, except for the research
  worktree exception below.
- **Research worktree exception:** the main agent may commit locally in a research worktree
  without asking each time; subagents still must not. Whenever the session's final commit is
  made, leave the research worktree in a clean Git state: commit its remaining work under this
  exception and verify that no tracked or untracked, non-ignored changes remain. The exception
  never permits pushing or any outward-facing action.

## Handoffs

### Write a handoff only when asked

Write, update or archive a handoff only when the principal explicitly asks for it in the
conversation — never automatically at the end of a session, at a milestone or on committing
work.

### Only the main agent writes handoffs

Only the main agent creates, changes or archives files under `agent-docs/handoffs/`. Subagents
may report facts or propose handoff text, but never edit a handoff themselves.

### Archive the old handoff

Before replacing `agent-docs/handoffs/current.md`, archive the previous handoff under
`agent-docs/handoffs/archive/`, as [generic-handoff.md](../.agents/skills/generic-handoff.md)
describes. Never overwrite an existing archive.

## Research worktrees

- Every Git worktree for the repository lives inside the repository folder. Local research
  worktrees use the ignored `worktrees/` directory and must never be committed into the main
  line.
- A research worktree is a disposable aid that helps agents grasp information more quickly
  between sessions — never the canonical or sole home of crucial knowledge. Always assume that
  the next session might not have it. Information needed by future sessions must have a durable
  home outside it whenever repository policy permits.
- If information is worth keeping for future sessions but current policy does not allow it in the
  main line, ask the principal how to handle it. Do not silently leave it only in a research
  worktree, delete it, or invent a policy workaround.
- A research worktree is local-only and never pushed. Local checkout, temporary-directory and
  similar local paths in its research artifacts need no privacy sanitization; do not spend
  cleanup work removing or rewriting them. This narrow exception permits no secrets, private
  keys, security-related environment values, private backups or unrelated identifying
  information, and it never applies to the main line or any outward-facing artifact.
- A recipe committed in the main line must not resolve or refer to a research worktree; a recipe
  that needs research-only inputs, artifacts or evidence belongs in the relevant research
  worktree.
- Only documentation about the worktrees themselves — the location policy, a research worktree's
  own manifest — may refer to research worktrees. Other documentation describes the reusable
  facts or procedure without naming or linking a worktree.

## Skills

### Skills live in `.agents/skills`

A procedure is a skill, and it is written under `.agents/skills/`. The pages under `agent-docs/`
hold the facts; a skill cites its page.

### A skill is named for its kind, with a local suffix

A skill file is `<generic-or-project>-<name>-<optional-local-suffix>.md`:

- `generic-` holds in any project; `project-` relies on this one. A file that would mix the two
  is split in two.
- A generic file links only to generic files, the project rules and `AGENTS.md`, so that it can
  be carried into another repository as it is: anything else of this project is named there in
  plain words and linked from the project side.
- A skill that relies on a local setup — on what is installed or configured on the principal's
  machine, not on the repository alone — carries the suffix `-local-<local-setup-name>`, so that
  nobody takes it for a procedure that holds anywhere.

## Reading of the rules

The top-level rules in [AGENTS.md](../AGENTS.md) and the rules above are binding; the notes below
record how agents put them into practice. Each item is marked **[settled]** once the principal
has confirmed it, and **[open]** until then.

### What is settled

- **[settled] Strong vs. weak copyleft.** Strong copyleft (GPL-2.0, GPL-3.0, AGPL) source code
  is never copied into or read for implementation of this project's permissive codebase
  ([AGENTS.md](../AGENTS.md#licensing)). Weak copyleft (LGPL, MPL and similar) may be used when
  properly contained without affecting the project's permissive license.
- **[settled] Security audit exemption.** Set in [AGENTS.md](../AGENTS.md#security-audit):
  widely adopted, community-vetted tools and dependencies on a version released at least **3
  months ago** are exempt from a manual pre-use code audit — except **all AI-related and
  AI-native projects** and **all FM-1 CFW ecosystem projects**, which are never eligible and
  must always be audited, or explicitly approved by the principal, before use or build-time
  execution.

### Tool admission and the ledger

**[open]** Applying [AGENTS.md](../AGENTS.md#security-audit) operationally:

1. **Auditable by default.** Every tool and dependency must be auditable (source available)
   unless the principal explicitly approves an exception, such as a closed toolchain or a waived
   tool.
2. **Exemption check.** The settled exemption above.
3. **Audit before execution.** When not exempt, inspect the source — especially build scripts
   (`build.rs`), proc-macros, install scripts and runtime host-access code — **before** building
   or running anything. Verify integrity (hashes, lockfiles) and check known vulnerability
   advisories.
4. **Ledger.** Every tool and key dependency in use has a row in the tool ledger with its
   version/pin, source, license, integrity/audit status and date; a tool not in the ledger is
   not used. The procedure is
   [generic-tools-and-pins.md](../.agents/skills/generic-tools-and-pins.md); where this project's
   ledger is, and how its pins move, is in
   [agent-rules-project.md](agent-rules-project.md#tool-admission-and-the-ledger).

### Handling weak-copyleft code

**[open]** How "contained without affecting the project's license" is applied:

**MPL-2.0** (file-level copyleft):

1. Keep it in its own files under `third_party/<project>/`, never blended into project files. Any
   project file that absorbs code from an MPL file becomes an MPL file.
2. Those files stay MPL-2.0, changed or not: keep their notices and publish every change to them.
3. The project's own code stays under its permissive license; MPL-2.0 §3.7 allows combining them
   into a "Larger Work".
4. The part's own `NOTICE.md` is canonical and names it: what, from where, version/commit,
   MPL-2.0, and that it is not under the repository's license. The root notice indexes the
   notices.
5. Anyone receiving a binary is told where the source of those files is.

**LGPL** (library-level copyleft):

1. Keep it as a separate library under `third_party/<project>/`.
2. Recipients of a binary must be able to relink it with a modified version of the library
   (library source, our object code or source, and build script). Because firmware images link
   statically, confirm this with the principal case by case.
3. Changes to the library stay LGPL and are published.
4. The part's own `NOTICE.md` names it; the root notice indexes the notices.

**Both:** the principal approves each weak-copyleft project by name before it is brought in.

**[open]** Code with no license statement is not read or used. Ask the principal first for any
other license (EPL, CDDL, EUPL, or custom text).

Permissive licenses accepted: MIT, BSD-2/-3-Clause, Apache-2.0, ISC, Zlib, 0BSD,
Unlicense/CC0.

### Documentation of copyleft projects

**[open]** "Code" is read as source code. The READMEs and documentation of copyleft projects may
be read for facts (hardware behavior, protocol descriptions, prior art), copying nothing from
them, code blocks included. Never open or read GPL source code to implement our code.

### Attribution

**[open]** Referenced code carries a comment where it is used — what was taken, from which project
at which version or commit, author, and license — and an entry in the owning notice: the part's
`NOTICE.md` for MPL-2.0 parts, otherwise the root notice, which indexes the notices. Facts taken
from documentation are cited by link or path in `agent-docs/`.

### `rm` with expanded paths

**[open]** Read as: the path is written literally, expanded by the agent rather than left to the
shell — `/private/var/folders/…/x`, not `$TMP/x` or `~/x`. The same caution is kept for other
destructive commands (`git clean`, `git reset --hard`, `git checkout -- .`) until the principal
says otherwise.

### No personal information

**[open]** Read as, across pages, skills, tools and commit messages: no operating-system version,
no CPU/RAM/disk specs of the principal's machine, no path outside the repository that is not
public knowledge, no user or account name, no host name.

What is kept: what a setup *needs*, and the versions of tools a build was verified with (for
reproducibility).

**[open]** Which skills rely on a local setup is the agent's call; the project rules name the
ones that do.
