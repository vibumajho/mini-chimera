# Skill (generic, local): the development environment on this machine

An extension of a project's environment skill; read that as well. **Use it** at the start of a
session on this machine, before the first build there, and whenever a build or a `selftest`
fails on it.

It is local: it names what is installed on this machine and nothing else about it
([agent-rules-generic.md](../../agent-docs/agent-rules-generic.md#no-personal-information)).

## On this machine

- Zig 0.17.1 and Just 1.40.0, through Homebrew; their admission is each project's tool ledger's
  business.
- git-lfs 3.7.0, already installed. Its one-time set-up was done at the principal's explicit
  direction — not a standing permission to edit Git configuration.
