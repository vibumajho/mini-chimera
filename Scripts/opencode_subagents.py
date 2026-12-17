#!/usr/bin/env python3
"""Read the local OpenCode subagent identity without dumping its config.

Commands::

    python3 Scripts/opencode_subagents.py show AGENT...
    python3 Scripts/opencode_subagents.py trailers AGENT...
    python3 Scripts/opencode_subagents.py selftest

The config is read from Path.home()/.config/opencode/opencode.jsonc.  This
tool never writes it, never prints it, and only resolves the explicitly named
agents' model/provider values.  JSONC comments, block comments, strings and
trailing commas are accepted; malformed JSONC, a missing config, an unknown
agent, a missing model or a malformed provider/model value fails clearly.

`trailers` prints the exact git co-author line for each requested agent, e.g.::

    Co-authored-by: OpenCode / GLM 5.3 Flash (subagent, provider: zai-coding-plan)

Exit 0 success, 1 selftest failure, 2 usage/config/agent/model error.
Python 3.12 or later; standard library only.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

CONFIG_REL = Path(".config") / "opencode" / "opencode.jsonc"
PROVIDER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
MODEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
MODEL_DISPLAY = {
    "glm-5.3-flash": "GLM 5.3 Flash",
    "deepseek-v4.1-flash": "DeepSeek 4.1 Flash",
}


class ToolError(ValueError):
    pass


def _strip_comments(text: str) -> str:
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            if end < 0:
                out.append(" " * (n - i))
                i = n
            else:
                out.append(" " * (end - i))
                out.append("\n")
                i = end + 1
            continue
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                raise ToolError("malformed config: unterminated block comment")
            segment = text[i : end + 2]
            out.append("".join("\n" if c == "\n" else " " for c in segment))
            i = end + 2
            continue
        out.append(ch)
        i += 1
    if in_string:
        raise ToolError("malformed config: unterminated string")
    return "".join(out)


def _strip_trailing_commas(text: str) -> str:
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def parse_jsonc(text: str) -> Any:
    """Parse the OpenCode JSONC subset without touching the filesystem."""
    cleaned = _strip_trailing_commas(_strip_comments(text.lstrip("\ufeff")))
    try:
        return json.loads(cleaned)
    except json.JSONDecodeError as exc:
        raise ToolError(f"malformed config: invalid JSON after comments: {exc.msg}") from None


def parse_model(raw: Any) -> tuple[str, str, str]:
    """Return (raw, provider, readable model) or refuse a malformed value."""
    if not isinstance(raw, str) or not raw or raw != raw.strip():
        raise ToolError("model must be a non-empty provider/model string")
    if raw.count("/") != 1:
        raise ToolError(f"malformed model {raw!r}: expected exactly one '/'")
    provider, model = raw.split("/")
    if not provider or not PROVIDER_RE.fullmatch(provider):
        raise ToolError(f"malformed provider in model {raw!r}")
    if not model or not MODEL_RE.fullmatch(model):
        raise ToolError(f"malformed model id in {raw!r}")
    display = MODEL_DISPLAY.get(model)
    if display is None:
        display = " ".join(part.capitalize() for part in model.split("-") if part)
        if not display:
            raise ToolError(f"malformed model id in {raw!r}")
    return raw, provider, display


def load_agents_from_text(text: str) -> dict[str, Any]:
    data = parse_jsonc(text)
    if not isinstance(data, dict):
        raise ToolError("malformed config: top-level value must be an object")
    agents = data.get("agents")
    if not isinstance(agents, dict):
        raise ToolError("config has no top-level 'agents' object")
    return agents


def load_agents(path: Path | None = None) -> dict[str, Any]:
    path = Path.home() / CONFIG_REL if path is None else path
    if not path.is_file():
        raise ToolError(f"config not found: {path}")
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ToolError(f"cannot read config: {exc}") from None
    return load_agents_from_text(text)


def resolve(agents: dict[str, Any], name: str) -> tuple[str, str, str]:
    entry = agents.get(name)
    if not isinstance(entry, dict):
        raise ToolError(f"unknown agent: {name}")
    if "model" not in entry:
        raise ToolError(f"agent {name!r} has no model")
    return parse_model(entry["model"])


def _requested(agents: dict[str, Any], names: list[str]) -> list[tuple[str, str, str, str]]:
    out: list[tuple[str, str, str, str]] = []
    for name in names:
        raw, provider, display = resolve(agents, name)
        out.append((name, raw, provider, display))
    return out


def show_lines(rows: list[tuple[str, str, str, str]]) -> list[str]:
    return [f"{name}: {raw}" for name, raw, _provider, _display in rows]


def trailer_lines(rows: list[tuple[str, str, str, str]]) -> list[str]:
    return [
        f"Co-authored-by: OpenCode / {display} (subagent, provider: {provider})"
        for _name, _raw, provider, display in rows
    ]


def selftest() -> int:
    checks = 0
    failed = 0

    def check(cond: bool, message: str) -> None:
        nonlocal checks, failed
        checks += 1
        if not cond:
            failed += 1
            print(f"FAIL: {message}")

    def raises(fn, needle: str, message: str) -> None:
        nonlocal checks, failed
        checks += 1
        try:
            fn()
        except ToolError as exc:
            if needle in str(exc):
                return
            failed += 1
            print(f"FAIL: {message}: got {exc!r}")
        else:
            failed += 1
            print(f"FAIL: {message}: no error")

    sample = r'''
    {
      // line comment
      "agents": {
        "x-flash-capable": {
          "model": "zai-coding-plan/glm-5.3-flash", // inline
          "note": "keeps // and /* inside strings",
        },
        /* block
           comment */
        "x-flash-free-200k": {
          "model": "opencode-go/deepseek-v4.1-flash",
        },
      },
    }
    '''
    agents = load_agents_from_text(sample)
    check(set(agents) == {"x-flash-capable", "x-flash-free-200k"},
          "JSONC comments/trailing commas and strings parse")
    rows = _requested(agents, ["x-flash-capable", "x-flash-free-200k"])
    check(show_lines(rows) == [
        "x-flash-capable: zai-coding-plan/glm-5.3-flash",
        "x-flash-free-200k: opencode-go/deepseek-v4.1-flash",
    ], "show renders only the requested raw provider/model")
    check(trailer_lines(rows) == [
        "Co-authored-by: OpenCode / GLM 5.3 Flash (subagent, provider: zai-coding-plan)",
        "Co-authored-by: OpenCode / DeepSeek 4.1 Flash (subagent, provider: opencode-go)",
    ], "trailers are exact")
    raises(lambda: resolve(agents, "missing"), "unknown agent", "unknown agent refused")
    raises(lambda: resolve(load_agents_from_text('{"agents": {"a": {}}}'), "a"),
           "has no model", "missing model refused")
    raises(lambda: load_agents_from_text('{"agents": []}'),
           "no top-level 'agents'", "missing agents object refused")
    for bad in ("no-slash", "a/b/c", " provider/model", "provider/", "/model",
                "provider/bad model"):
        raises(lambda b=bad: parse_model(b), "model", f"malformed model refused: {bad!r}")
    raises(lambda: resolve(load_agents_from_text('{"agents": {"a": {"model": 3}}}'), "a"),
           "model must be", "non-string model refused")
    raises(lambda: load_agents(Path("/definitely/not/a/real/opencode.jsonc")),
           "config not found", "missing config refused")
    raises(lambda: parse_jsonc('{"agents": /* never closed'), "unterminated block",
           "unterminated comment refused")

    print(f"opencode-subagents selftest: {checks} checks, {failed} failed")
    return 1 if failed else 0


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: Scripts/opencode_subagents.py show|trailers AGENT... | selftest",
              file=sys.stderr)
        return 2
    command = argv[1]
    if command == "selftest":
        return selftest()
    if command not in ("show", "trailers") or len(argv) < 3:
        print("usage: Scripts/opencode_subagents.py show|trailers AGENT... | selftest",
              file=sys.stderr)
        return 2
    try:
        agents = load_agents()
        rows = _requested(agents, argv[2:])
        for line in (show_lines(rows) if command == "show" else trailer_lines(rows)):
            print(line)
        return 0
    except ToolError as exc:
        print(f"opencode-subagents: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
