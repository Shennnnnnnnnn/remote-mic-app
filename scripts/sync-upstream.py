#!/usr/bin/env python3
"""Prepare and publish tested upstream merges for this personal fork.

Preparation only writes temporary refs/worktrees. Publication never executes
candidate code, requires unchanged remote tips, and updates both refs atomically.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


BRANCHES = {"main": "main", "adapter": "feat/jmgo-chromecast-adapter"}
UPSTREAM = "https://github.com/HD838A/remote-mic-app.git"
SHA = re.compile(r"[0-9a-f]{40}\Z")


def git(root, *args, check=True):
    return subprocess.run(
        ["git", "-C", str(root), *args], check=check, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
    )


def ancestor(root, older, newer):
    result = git(root, "merge-base", "--is-ancestor", older, newer, check=False)
    if result.returncode not in (0, 1):
        raise RuntimeError(result.stderr)
    return result.returncode == 0


def output(name, value):
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
            stream.write(f"{name}={value}\n")


def prepare(root, directory, upstream=UPSTREAM):
    directory.mkdir(parents=True, exist_ok=False)
    git(root, "fetch", "--no-tags", "origin", *[
        f"refs/heads/{branch}:refs/remotes/sync/{key}"
        for key, branch in BRANCHES.items()
    ])
    git(root, "fetch", "--no-tags", upstream, "refs/heads/main")
    upstream_sha = git(root, "rev-parse", "FETCH_HEAD").stdout.strip()
    plan = {"schema": 1, "upstream": upstream_sha, "branches": {}}
    source = upstream_sha
    for key, branch in BRANCHES.items():
        base = git(root, "rev-parse", f"refs/remotes/sync/{key}").stdout.strip()
        worktree = directory / f"worktree-{key}"
        git(root, "worktree", "add", "--detach", str(worktree), base)
        try:
            # A merge preserves local commits and fails on conflicts; never rebase,
            # reset, select one side, or overwrite a remote ref to make progress.
            if not ancestor(root, source, base):
                git(worktree, "-c", "user.name=github-actions[bot]", "-c",
                    "user.email=41898282+github-actions[bot]@users.noreply.github.com",
                    "merge", "--no-ff", "--no-edit", source,
                    "-m", f"ci 同步上游主线到 {branch}")
            head = git(worktree, "rev-parse", "HEAD").stdout.strip()
            changed = head != base
            plan["branches"][key] = {
                "branch": branch, "base": base, "head": head, "changed": changed,
            }
            if changed:
                git(worktree, "bundle", "create", str(directory / f"{key}.bundle"),
                    "HEAD", f"^{base}")
            # The adapter must retain both its own history and the fork's main.
            source = head
        finally:
            # These are new, disposable worktrees owned by this invocation.
            # A failed merge is deliberately left for the runner to dispose of.
            if git(worktree, "status", "--porcelain").stdout == "":
                git(root, "worktree", "remove", str(worktree))

    (directory / "plan.json").write_text(json.dumps(plan, indent=2) + "\n")
    lanes = []
    if plan["branches"]["main"]["changed"]:
        lanes.append({"target": "main", "chromecast": "0"})
    if plan["branches"]["adapter"]["changed"]:
        lanes.extend({"target": "adapter", "chromecast": flag} for flag in ("0", "1"))
    output("changed", str(bool(lanes)).lower())
    output("matrix", json.dumps({"include": lanes}, separators=(",", ":")))
    return plan


def load_plan(directory):
    plan = json.loads((directory / "plan.json").read_text())
    if plan.get("schema") != 1 or not SHA.fullmatch(plan.get("upstream", "")):
        raise ValueError("Invalid upstream sync plan")
    if set(plan.get("branches", {})) != set(BRANCHES):
        raise ValueError("Unexpected sync targets")
    for key, branch in BRANCHES.items():
        entry = plan["branches"][key]
        if (entry.get("branch") != branch
                or not all(SHA.fullmatch(entry.get(field, "")) for field in ("base", "head"))
                or type(entry.get("changed")) is not bool
                or entry["changed"] != (entry["base"] != entry["head"])):
            raise ValueError("Invalid branch identity")
    return plan


def restore(root, directory, key):
    plan = load_plan(directory)
    entry = plan["branches"][key]
    if entry["changed"]:
        git(root, "bundle", "verify", str(directory / f"{key}.bundle"))
        git(root, "fetch", "--no-tags", str(directory / f"{key}.bundle"), "HEAD")
        if git(root, "rev-parse", "FETCH_HEAD").stdout.strip() != entry["head"]:
            raise ValueError("Bundle does not match candidate identity")
    if not ancestor(root, entry["base"], entry["head"]):
        raise ValueError("Candidate would discard existing history")
    return plan


def publish(root, directory):
    plan = load_plan(directory)
    # Both tips are checked, even when only one branch needs an update.
    remote = git(root, "ls-remote", "--heads", "origin", *BRANCHES.values()).stdout
    tips = dict(line.split()[::-1] for line in remote.splitlines())
    for key, branch in BRANCHES.items():
        if tips.get(f"refs/heads/{branch}") != plan["branches"][key]["base"]:
            raise RuntimeError(f"Remote {branch} changed during validation; retry next run")
        restore(root, directory, key)
    main = plan["branches"]["main"]["head"]
    adapter = plan["branches"]["adapter"]["head"]
    if not ancestor(root, plan["upstream"], main) or not ancestor(root, main, adapter):
        raise ValueError("Candidate does not contain the expected upstream/main history")
    changed = [entry for entry in plan["branches"].values() if entry["changed"]]
    if not changed:
        return
    # Include unchanged refs too. Ordinary fast-forward checks reject concurrent
    # commits after ls-remote, and --atomic prevents a partially updated pair.
    # No force option is used, even with an explicit expected old SHA.
    entries = list(plan["branches"].values())
    git(root, "push", "--atomic", "origin", *[
        f"{entry['head']}:refs/heads/{entry['branch']}" for entry in entries
    ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "restore", "publish"))
    parser.add_argument("--directory", required=True, type=Path)
    parser.add_argument("--target", choices=BRANCHES)
    args = parser.parse_args()
    root = Path.cwd()
    directory = args.directory.resolve()
    if args.action == "prepare":
        plan = prepare(root, directory)
    elif args.action == "restore":
        if not args.target:
            parser.error("restore requires --target")
        plan = restore(root, directory, args.target)
        git(root, "checkout", "--detach", plan["branches"][args.target]["head"])
    else:
        publish(root, directory)
        plan = load_plan(directory)
    print(json.dumps(plan, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (subprocess.CalledProcessError, RuntimeError, ValueError) as error:
        print(getattr(error, "stderr", str(error)), file=sys.stderr)
        sys.exit(1)
