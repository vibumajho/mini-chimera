# Skill (generic): run and optimize tests

**Read this before running, writing, or delegating tests.** The binding rules — time budgets,
`LONG TEST`, parallelism, the worker count — are in
[agent-rules-generic.md](../../agent-docs/agent-rules-generic.md#tests); this is the procedure
for applying them. A project's runner and manifests are in its own testing skill.

For a group of independent expected-pass checks, present a brief checklist and follow
[the free-subagent rule](../../agent-docs/agent-rules-generic.md#larger-check-groups-use-free-subagents).
Always-run checks belong in recipe prerequisites as specified in that section; do not repeat them
manually around the same operation.

## Time is evidence

Set an actual timeout for every scenario. A four-second test whose work should take 50 ms still
needs an explanation, even inside the budget. Report per-scenario time and total wall time.

Mark **`LONG TEST`** in the recipe and manifest with a measured time, an explicit larger budget,
and the reason. Strict and exhaustive cases belong outside the default suite unless they are
short enough for routine use.

## Build once, then fan out

Do not let branches run `just`, `cargo run`, Docker, or a compiler: they serialize on locks and
race on shared output directories. A data dependency or shared mutable state can justify an
ordering; write that reason down. Raising parallelism also means watching for CPU-contention
regressions.

## Writing parallel-ready scenarios

Keep an ordinary run for compatibility, but let a manifest select one independent scenario.

Do not pass information between independent scenarios through a previous test. Derive it from
authoritative input or run a tiny independent discovery step. Every branch must validate the
facts it relies on.

Replace fixed dwells with bounded polling only when the wait is not itself evidence. Keep
protocol timeouts, absence-of-write windows, and other timing assertions intact. Never trade
away a check for speed; pin the branch's exact check count in the manifest.

## Long and serial exceptions

Some phases are deliberately serial because one creates the state the next must attack. Explain
that dependency rather than splitting it into vacuous independent processes.
