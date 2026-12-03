#!/usr/bin/env python3
"""Count the compiler diagnostics in an xcodebuild log, deduplicated.

Used by Scripts/targeted-concurrency-inventory.sh (CONCURRENCY.md, "Build-setting ratchet";
architecture review 2026-11, concurrency-model#6). A diagnostic is a line of the form
`<path>:<line>:<column>: warning|error: <message>`. xcodebuild can print one diagnostic more
than once (one batch compile printing a warning twice, or a whole-module task and a batch
compile both printing it), so each is counted once by its key, `<path>:<line>: <message>`,
where the path is taken from the repository's root. The column is not in the key, so one
message reported at two columns of a line counts once: `Task.detached { … }` returning a
`CNContact` is reported at `Task` and again at `detached`.

Diagnostics are bucketed by where the file is: `esc-chatmail/` is the app target,
`esc-chatmailTests/` the test target, and anything else (a package checkout, a generated
file) is "other", listed but in neither target's count. A diagnostic with no source
location (`<unknown>:0: warning: …`, such as a key path the compiler forms itself) goes to
the target whose task printed it, read from the task's header line
(`… (in target 'esc-chatmail' from project 'esc-chatmail')`), and names no file.

Writes to <output-dir>: warnings-app.txt, warnings-tests.txt, warnings-other.txt,
errors.txt (sorted, one key per line) and summary.md (the counts as Markdown, for the job
summary). Exits 0 whatever it counts: a count is a report, never a verdict.
"""

import argparse
import collections
import os
import re
import subprocess

DIAGNOSTIC = re.compile(
    r"^(?P<path>/[^:\n]+):(?P<line>\d+):(?P<column>\d+): (?P<kind>warning|error): (?P<message>.+)$"
)
UNLOCATED = re.compile(r"^(?P<path><unknown>):(?P<line>\d+): (?P<kind>warning|error): (?P<message>.+)$")
TASK_TARGET = re.compile(r"\(in target '(?P<target>[^']+)' from project '[^']+'\)")
TARGET_BUCKETS = {"esc-chatmail": "app", "esc-chatmailTests": "tests"}
GROUP = re.compile(r"\[#(?P<group>[A-Za-z0-9]+)\]")
BUCKETS = (("app", "esc-chatmail/"), ("tests", "esc-chatmailTests/"))


def bucket_of(relative_path):
    for name, prefix in BUCKETS:
        if relative_path.startswith(prefix):
            return name
    return "other"


def relative_to_root(path, root):
    resolved = os.path.realpath(path)
    if resolved.startswith(root + os.sep):
        return resolved[len(root) + 1:]
    return resolved


def toolchain():
    lines = []
    for command in (["xcodebuild", "-version"], ["xcrun", "swiftc", "--version"]):
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=120)
            lines.extend(line for line in result.stdout.splitlines() if line.strip())
        except (OSError, subprocess.SubprocessError) as error:
            lines.append(f"{' '.join(command)}: unavailable ({error.__class__.__name__})")
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("log", help="the xcodebuild log")
    parser.add_argument("output_dir", help="where the lists and summary.md are written")
    parser.add_argument("--repo-root", required=True, help="the repository's root")
    parser.add_argument("--build-status", type=int, required=True, help="xcodebuild's exit status")
    arguments = parser.parse_args()

    root = os.path.realpath(arguments.repo_root)
    warnings = {name: set() for name in ("app", "tests", "other")}
    errors = set()
    target = None
    with open(arguments.log, encoding="utf-8", errors="replace") as log:
        for raw in log:
            text = raw.rstrip("\n")
            header = TASK_TARGET.search(text)
            if header is not None and not text.startswith(("/", "<unknown>")):
                target = header["target"]
                continue
            match = DIAGNOSTIC.match(text)
            if match is not None:
                path = relative_to_root(match["path"], root)
                bucket = bucket_of(path)
            else:
                match = UNLOCATED.match(text)
                if match is None:
                    continue
                path = match["path"]
                bucket = TARGET_BUCKETS.get(target, "other")
            key = f"{path}:{match['line']}: {match['message'].strip()}"
            if match["kind"] == "error":
                errors.add(key)
            else:
                warnings[bucket].add(key)

    os.makedirs(arguments.output_dir, exist_ok=True)
    for name, keys in warnings.items():
        write_list(os.path.join(arguments.output_dir, f"warnings-{name}.txt"), keys)
    write_list(os.path.join(arguments.output_dir, "errors.txt"), errors)

    summary = render_summary(warnings, errors, arguments.build_status)
    with open(os.path.join(arguments.output_dir, "summary.md"), "w", encoding="utf-8") as file:
        file.write(summary)
    print(summary)


def write_list(path, keys):
    with open(path, "w", encoding="utf-8") as file:
        for key in sorted(keys):
            file.write(key + "\n")


def files_of(keys):
    return {key.split(":", 1)[0] for key in keys} - {"<unknown>"}


def groups_of(keys):
    counts = collections.Counter()
    for key in keys:
        found = GROUP.findall(key)
        counts[found[-1] if found else "(no group printed)"] += 1
    return counts


def render_summary(warnings, errors, build_status):
    lines = ["## `targeted` strict-concurrency inventory (advisory)", ""]
    lines.append(
        "The app and the test target built for testing from a clean DerivedData with "
        "`SWIFT_STRICT_CONCURRENCY=targeted SWIFT_TREAT_WARNINGS_AS_ERRORS=NO` on the command "
        "line, warnings deduplicated by file:line:message. Nothing waits on this; the local "
        "Xcode 27.2 inventory it sits beside is in `CONCURRENCY.md` (\"Build-setting ratchet\")."
    )
    lines.append("")
    if build_status == 0:
        lines.append("Build: **succeeded**.")
    else:
        lines.append(
            f"Build: **failed** (xcodebuild exit {build_status}). A failed build stops early, "
            "so the counts below are partial. `errors.txt` in the artifact lists the errors the "
            "compiler placed in a file; a failure of xcodebuild itself is only in the build log."
        )
    lines += ["", "Toolchain:", "", "```"] + toolchain() + ["```", ""]
    lines += [
        "| | Count | Files |",
        "|---|---:|---:|",
        f"| App target warnings (`esc-chatmail/`) | {len(warnings['app'])} | {len(files_of(warnings['app']))} |",
        f"| Test target warnings (`esc-chatmailTests/`) | {len(warnings['tests'])} | {len(files_of(warnings['tests']))} |",
        f"| Other warnings (neither target's sources) | {len(warnings['other'])} | {len(files_of(warnings['other']))} |",
        f"| Errors | {len(errors)} | {len(files_of(errors))} |",
        "",
    ]
    unlocated = {name: sum(key.startswith("<unknown>:") for key in keys) for name, keys in warnings.items()}
    if any(unlocated.values()):
        lines += [
            f"Of these, {unlocated['app']} app, {unlocated['tests']} test and {unlocated['other']} other "
            "warnings have no source location (`<unknown>:0`): each is counted for the target whose "
            "compile printed it, in no file.",
            "",
        ]
    app_groups = groups_of(warnings["app"])
    test_groups = groups_of(warnings["tests"])
    names = sorted(set(app_groups) | set(test_groups), key=lambda name: (-(app_groups[name] + test_groups[name]), name))
    if names:
        lines += ["By diagnostic group:", "", "| Group | App | Tests |", "|---|---:|---:|"]
        lines += [f"| {name} | {app_groups[name]} | {test_groups[name]} |" for name in names]
        lines.append("")
    return "\n".join(lines)


if __name__ == "__main__":
    main()
