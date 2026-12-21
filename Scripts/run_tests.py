#!/usr/bin/env python3
"""Run the engine scenario tests in parallel.

Contract with the engine test executable (engine/tests/test_engine.c):

  <exe> --list          prints one line per scenario: "name<TAB>expected_checks"
  <exe> <name>          runs that one independent scenario; success is exit
                        status 0 and a reported CHECKS count equal to the
                        expected count from --list. The CHECKS line is any
                        output line containing "CHECKS" followed by an integer
                        (CHECKS 12 / CHECKS=12 / CHECKS: 12 all accepted).

The runner never compiles or builds anything: it only executes the binary it
was given. Scenarios are independent: they run in parallel with
max(1, cpu_count - 2) workers, each with a 20-second timeout, each with its
own captured output. The runner fails (exit 1) if any branch fails.

Usage:
    python3 Scripts/run_tests.py <path-to-test-exe>

Exit codes: 0 all scenarios passed, 1 at least one failed, 2 usage error.
Standard library only; no third-party dependencies.
"""

import concurrent.futures
import os
import re
import subprocess
import sys
import time

TIMEOUT_S = 20.0
CHECKS_RE = re.compile(r"\bCHECKS[:= ]+([0-9]+)\b")


def fail(message):
    print(f"run_tests: {message}", file=sys.stderr)
    sys.exit(1)


def usage_error(message):
    print(__doc__.strip(), file=sys.stderr)
    print(f"\nrun_tests: {message}", file=sys.stderr)
    sys.exit(2)


def parse_list_output(output):
    scenarios = []
    seen = set()
    for line in output.splitlines():
        line = line.strip()
        if not line:
            continue
        fields = line.split("\t")
        if len(fields) != 2:
            fail(f"--list line is not 'name<TAB>count': {line!r}")
        name, count_text = fields[0].strip(), fields[1].strip()
        if not name:
            fail(f"--list line has an empty scenario name: {line!r}")
        try:
            expected = int(count_text)
        except ValueError:
            fail(f"--list line has a non-integer check count: {line!r}")
        if name in seen:
            fail(f"--list lists scenario {name!r} twice")
        seen.add(name)
        scenarios.append((name, expected))
    if not scenarios:
        fail("no scenarios discovered from '--list' (contract mismatch?)")
    return scenarios


def run_scenario(exe, name, expected):
    started = time.monotonic()
    try:
        proc = subprocess.run(
            [exe, name],
            capture_output=True,
            text=True,
            timeout=TIMEOUT_S,
        )
    except subprocess.TimeoutExpired:
        return {
            "name": name,
            "ok": False,
            "reason": f"TIMEOUT after {TIMEOUT_S:g}s",
            "seconds": time.monotonic() - started,
            "checks": None,
            "expected": expected,
            "output": "",
        }
    seconds = time.monotonic() - started
    match = None
    for match in CHECKS_RE.finditer(proc.stdout):
        pass
    if proc.returncode != 0:
        return {
            "name": name,
            "ok": False,
            "reason": f"exit status {proc.returncode}",
            "seconds": seconds,
            "checks": int(match.group(1)) if match else None,
            "expected": expected,
            "output": proc.stdout + proc.stderr,
        }
    if match is None:
        return {
            "name": name,
            "ok": False,
            "reason": "no CHECKS count reported",
            "seconds": seconds,
            "checks": None,
            "expected": expected,
            "output": proc.stdout + proc.stderr,
        }
    checks = int(match.group(1))
    if checks != expected:
        return {
            "name": name,
            "ok": False,
            "reason": f"CHECKS {checks} != expected {expected} from --list",
            "seconds": seconds,
            "checks": checks,
            "expected": expected,
            "output": proc.stdout + proc.stderr,
        }
    return {
        "name": name,
        "ok": True,
        "reason": "ok",
        "seconds": seconds,
        "checks": checks,
        "expected": expected,
        "output": "",
    }


def main(argv):
    if len(argv) != 2:
        usage_error("expected exactly one argument: the test executable path")
    exe = argv[1]
    if not os.path.isfile(exe):
        usage_error(f"test executable not found: {exe}")

    listed = subprocess.run(
        [exe, "--list"], capture_output=True, text=True, timeout=TIMEOUT_S
    )
    if listed.returncode != 0:
        fail(f"'{exe} --list' failed with exit status {listed.returncode}: "
             f"{listed.stderr.strip()}")
    scenarios = parse_list_output(listed.stdout)
    print(f"{len(scenarios)} scenario(s) discovered from --list")

    workers = max(1, (os.cpu_count() or 1) - 2)
    print(f"running with {workers} worker(s), {TIMEOUT_S:g}s timeout per scenario")
    wall_started = time.monotonic()

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {
            pool.submit(run_scenario, exe, name, expected): name
            for name, expected in scenarios
        }
        for future in concurrent.futures.as_completed(futures):
            result = future.result()
            results.append(result)
            status = "PASS" if result["ok"] else "FAIL"
            checks = result["checks"] if result["checks"] is not None else "?"
            print(
                f"{status} {result['name']}: {result['seconds']:.2f}s "
                f"CHECKS {checks}/{result['expected']}"
                + ("" if result["ok"] else f" -- {result['reason']}")
            )

    wall = time.monotonic() - wall_started
    results.sort(key=lambda r: r["name"])
    failed = [r for r in results if not r["ok"]]
    print()
    for r in results:
        checks = r["checks"] if r["checks"] is not None else "?"
        print(f"  {r['name']:<32} {r['seconds']:8.2f}s  CHECKS {checks}/{r['expected']}")
    print(
        f"\n{len(results) - len(failed)}/{len(results)} passed, "
        f"{len(failed)} failed, wall time {wall:.2f}s"
    )
    for r in failed:
        print(f"FAILED {r['name']}: {r['reason']}", file=sys.stderr)
        if r["output"]:
            print(r["output"], file=sys.stderr)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main(sys.argv)
