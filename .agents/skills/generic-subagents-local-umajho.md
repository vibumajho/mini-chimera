# Skill (generic, local): delegating to subagents

An extension of `$REPO_ROOT/.agents/skills/generic-subagents.md`; read that skill as well, and
**use it** with it for every delegation on this machine.

It is local: **which agents there are is local configuration**, set up on this machine and no
part of the project — and the harness here is OpenCode.

## Which

The principal's word for this machine:

- `x-flash-free-200k` — DeepSeek 4.1 Flash, the first choice for a bounded job that fits its 200K context:
  inventories, focused reviews, small implementations and tests. Bulk independent checks fan out
  here first, before any paid tier.
- `x-flash-fast` — DeepSeek 4.1 Flash, the larger-context choice for extraction and implementation:
  dependencies, workflows, endpoints, lists, and work that will not fit 200K.
- `x-flash-capable` — GLM 5.3 Flash, for bounded implementation and test work. At most 2 in parallel at the same time.
- `x-smart` — GLM 5.3, architecture and judgement: how a system is put together, what an API offers. At most 2 in parallel at the same time.

Anywhere else, the agents are whatever that machine's configuration offers
([agent-rules-generic.md](../../agent-docs/agent-rules-generic.md#the-subagent-skills-are-required-reading)).

## Confirming identity before commits, here

The harness is OpenCode: an agent's model and provider are in
`~/.config/opencode/opencode.jsonc`, each agent's `model` being `provider/model`. In this
repository the helper that extracts them is `Scripts/opencode_subagents.py`; ask it before writing
a trailer:

```sh
python3 Scripts/opencode_subagents.py show x-flash-capable x-flash-free-200k
python3 Scripts/opencode_subagents.py trailers x-flash-capable x-flash-free-200k
```

`show` prints only the requested agent's raw `provider/model`; `trailers` prints the exact
`Co-authored-by:` line to use. The tool reads only those requested values from the local
OpenCode config, never prints or writes the whole config, and leaves the config untouched.
