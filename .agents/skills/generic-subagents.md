# Skill (generic): delegating to subagents

**Use it** when delegating coding tasks, codebase reading, inventories, audits, or
independent parallel units of work. Under [AGENTS.md](../../AGENTS.md), the main agent acts
as tech lead (planning, coordination, evaluation) and delegates coding tasks to subagents
unless the principal explicitly restricts editing to the main agent.

The local skill, `$REPO_ROOT/.agents/skills/generic-subagents-local-*.md`, names the agents of
one machine, and the helper that confirms their models, when it exists. A project's own
boundaries are in its own subagent skill, when it has one.

### Low-level code restriction (principal's direction, 2026-11-27)

DeepSeek 4.1 Flash may review low-level code but
must not **write** it. Low-level code means assembly, MMIO/register/ABI/hardware-driver
code, C/C++/Zig/unsafe Rust, and memory/concurrency-ordering primitives. **Safe Rust counts as
high-level code and is permitted.**

## Confirming identity before commits

Do not guess a subagent's model or provider: read them from the agent harness's configuration,
extracting only what a trailer needs. The local skill says where that configuration is on the
machine, and names the helper that reads it. Any commit incorporating subagent work includes a
`Co-authored-by:` trailer following [AGENTS.md](../../AGENTS.md#git).

## The brief

A subagent starts with none of this conversation. Give it everything: the repository's path,
the commit in use, the goal, who will read the report, what to skip. And then:

- **Read-only, said plainly.** No edits, no builds, no scripts run, no network, no
  `git submodule`.
- **Evidence or nothing.** Every claim with `path:line`, and labelled — read in source, stated
  in a document, or inferred. "Not found" over a guess.

## While they run

In the background, several at once — **including more than one instance of the same agent
type**. Independent tasks get independent sessions; a model or agent name is not a reason to
serialize the work. Do not read what they are reading. Do what does not depend on them:
build, test, read the primary documents, verify a tool.

## After

**A report is a lead, not a fact.** Before any of it goes into `agent-docs/` or into code, open the
lines it cites and see for yourself. In that session every claim that was spot-checked held —
because it was checked. A report's driest section may be the one that finds the file that
changes the rules: read them all.

A raw report does not go into the repository. What survives of it goes into the pages, cited
to the source.
