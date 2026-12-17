# Skill (generic): change the docs, the rules or the tools

**Use it** when adding a rule, a page or a skill; when a tool is written.

## Where things go

| | Where |
|---|---|
| Human-maintained docs (read-only for agents; always take precedence) | `README.md`, `LICENSE`, `AGENTS.md`, `docs/**/*` — never create or edit; recommend changes to the principal instead |
| Agent-extended project rules | [agent-rules-generic.md](../../agent-docs/agent-rules-generic.md) and [agent-rules-project.md](../../agent-docs/agent-rules-project.md) — never `AGENTS.md` |
| A page: facts & architecture notes | `agent-docs/` |
| A skill: a reusable procedure or knowledge, never current state | `.agents/skills/` |
| A skill that relies on a local setup — what is installed or configured on the principal's machine | `.agents/skills/`, named with the suffix `-local-<local-setup-name>` |
| What was taken from another project | the owning folder's `NOTICE.md` when it has one (canonical and self-contained); otherwise the root notice, which also indexes the folder notices |
| A tool or key dependency in use | a row in the project's tool ledger |

## Rules

- Top-level rules live in [AGENTS.md](../../AGENTS.md) (maintained exclusively by the
  principal). Rules extended by agents live in
  [agent-rules-generic.md](../../agent-docs/agent-rules-generic.md) (any project) and
  [agent-rules-project.md](../../agent-docs/agent-rules-project.md) (this one): binding rules
  first, operational readings below, each item **[settled]** or **[open]**. Nothing is marked
  settled that the principal has not confirmed.

## Pages and skills

- **A page holds facts; a skill holds a reusable procedure or knowledge.** *What is at `0x10800`*
  is a page. *How to run a probe* is a skill. A skill cites its page for the facts; nothing is
  written twice. Physical approval, pin lifecycle, physical outcomes and verification
  results never go into a skill. The complete ownership rule is
  [one canonical home per fact](../../agent-docs/agent-rules-generic.md#documentation-has-one-canonical-home-per-fact).
- **Nothing personal about the principal** — no machine specification, no path outside the
  repository, no account
  ([agent-rules-generic.md](../../agent-docs/agent-rules-generic.md#no-personal-information)).
  A setup is described by what it needs.
- **Never edit human-maintained files** (`README.md`, `LICENSE`, `AGENTS.md`, `docs/**/*`).
  Propose changes to the principal instead ([AGENTS.md](../../AGENTS.md#documentation-ownership)).
- **A command written into a page or a skill is run as written** — from the directory it
  names, with the options it shows — before it is committed. Commands were once written up
  before they had ever been run with an argument, and were broken.

## Tools

- **Say what failed, and why**, on stderr. Exit 0 when all is well, 1 for a failure, 2 for a
  refusal or a usage error.
- **The usage is the docstring.** A tool run with no command prints it. Keep the two the same.
- **Test the refusals too.** A tool that guards something is tested by asking it for what it
  refuses.
- **After a change**: run the project's check for the changed tool — compile-check, selftest —
  and every command of a page or a skill that the change touches, as it is written there.

### Pitfalls met

- `argparse` reads `-c -mcpu=r3` as `-c` followed by another option. Rewrite such a pair to
  `--cflag=-mcpu=r3` before parsing.
- `argparse` takes a leading option for its own even after `nargs=argparse.REMAINDER`, so
  `fm1_emu.py emu --bin X` lost its `--bin`. A command that passes the rest through takes its
  arguments before argparse.
- **cargo's index cache files are NUL-separated**, not lines. A reader that splits on newlines
  sees one record, and the first `yanked` flag in it — some ancient version's, not the
  pinned one's. Parse the records, and read a "none" result only after checking that
  something was found.
- A replacement handed to Python's `re.subn` through a function is not a template: a `\1`
  in it stays as typed, instead of standing for the captured text. It replaced a list item
  with a literal `\16.` once — the item was lost, not kept. After a scripted edit, search the
  files for a backslash followed by a digit, and look at what the edit touched.

## Check the links

After a change, check every local link, and every anchor, from the repository's root. The
command, and the files it covers, are the project's own: a project keeps them in its
docs-and-tools skill.

Only the active documentation is covered. Handoffs are excluded because current and archived
handoffs are immutable snapshots: their relative links describe the tree at writing time and are
not rewritten after later moves.
