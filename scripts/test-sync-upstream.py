#!/usr/bin/env python3
"""Integration tests for the persistent fork synchronization controller."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("sync_upstream", SCRIPTS / "sync-upstream.py")
sync = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync)


def git(root, *args):
    return sync.git(root, *args).stdout.strip()


def commit(root, filename, text):
    (root / filename).parent.mkdir(parents=True, exist_ok=True)
    (root / filename).write_text(text + "\n")
    git(root, "add", filename)
    git(root, "-c", "user.name=Sync Test", "-c", "user.email=sync@example.invalid",
        "commit", "-m", f"test {filename}")
    return git(root, "rev-parse", "HEAD")


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="sayall-upstream-sync-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        seed = self.root / "seed"
        seed.mkdir()
        git(seed, "init", "--initial-branch=main")
        self.initial = commit(seed, "shared.txt", "initial")
        self.origin = self.root / "origin.git"
        self.upstream = self.root / "upstream.git"
        git(self.root, "clone", "--bare", str(seed), str(self.origin))
        git(self.root, "clone", "--bare", str(seed), str(self.upstream))
        self.client = self.root / "client"
        git(self.root, "clone", str(self.origin), str(self.client))
        git(self.client, "checkout", "-b", sync.BRANCHES["adapter"])
        self.adapter = commit(self.client, "adapter.txt", "local adapter")
        git(self.client, "push", "origin", sync.BRANCHES["adapter"])
        git(self.client, "checkout", "main")
        self.main = commit(self.client, "fork.txt", "local automation")
        git(self.client, "push", "origin", "main")
        self.author = self.root / "upstream-author"
        git(self.root, "clone", str(self.upstream), str(self.author))
        self.directory = self.root / "candidates"

    def advance_upstream(self, filename="upstream.txt", text="official update"):
        result = commit(self.author, filename, text)
        git(self.author, "push", "origin", "main")
        return result

    def prepare(self):
        return sync.prepare(self.client, self.directory, str(self.upstream))

    def tips(self):
        return {key: git(self.origin, "rev-parse", branch)
                for key, branch in sync.BRANCHES.items()}

    def change_plan(self, mutate):
        path = self.directory / "plan.json"
        plan = json.loads(path.read_text())
        mutate(plan)
        path.write_text(json.dumps(plan))

    def test_update_preserves_both_histories_and_publishes(self):
        upstream = self.advance_upstream()
        before = self.tips()
        plan = self.prepare()
        self.assertEqual(before, self.tips(), "Preparation must not publish")
        sync.publish(self.client, self.directory)
        after = self.tips()
        for key in sync.BRANCHES:
            self.assertEqual(after[key], plan["branches"][key]["head"])
            self.assertTrue(sync.ancestor(self.origin, before[key], after[key]))
            self.assertTrue(sync.ancestor(self.origin, upstream, after[key]))
        self.assertTrue(sync.ancestor(self.origin, after["main"], after["adapter"]))
        self.assertEqual(git(self.origin, "show", f"{after['adapter']}:adapter.txt"), "local adapter")
        self.assertEqual(git(self.origin, "show", f"{after['adapter']}:fork.txt"), "local automation")

    def test_rerun_is_noop(self):
        self.advance_upstream()
        self.prepare()
        sync.publish(self.client, self.directory)
        before = self.tips()
        self.directory = self.root / "second-candidates"
        plan = self.prepare()
        self.assertFalse(any(entry["changed"] for entry in plan["branches"].values()))
        sync.publish(self.client, self.directory)
        self.assertEqual(before, self.tips())

    def test_upstream_current_but_adapter_still_needs_main(self):
        plan = self.prepare()
        self.assertFalse(plan["branches"]["main"]["changed"])
        self.assertTrue(plan["branches"]["adapter"]["changed"])
        sync.publish(self.client, self.directory)
        self.assertEqual(self.main, self.tips()["main"])
        self.assertTrue(sync.ancestor(self.origin, self.main, self.tips()["adapter"]))

    def test_upstream_conflict_changes_no_remote_branch(self):
        commit(self.client, "shared.txt", "fork edit")
        git(self.client, "push", "origin", "main")
        self.advance_upstream("shared.txt", "official edit")
        before = self.tips()
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        self.assertEqual(before, self.tips())
        self.assertFalse((self.directory / "plan.json").exists())

    def test_adapter_conflict_changes_no_remote_branch(self):
        git(self.client, "checkout", sync.BRANCHES["adapter"])
        commit(self.client, "shared.txt", "adapter edit")
        git(self.client, "push", "origin", sync.BRANCHES["adapter"])
        self.advance_upstream("shared.txt", "official edit")
        before = self.tips()
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        self.assertEqual(before, self.tips())

    def test_each_stale_branch_stops_all_updates(self):
        for key, branch in sync.BRANCHES.items():
            with self.subTest(branch=branch):
                self.directory = self.root / f"candidates-{key}"
                self.prepare()
                git(self.client, "checkout", branch)
                commit(self.client, f"concurrent-{key}.txt", "concurrent change")
                git(self.client, "push", "origin", branch)
                before = self.tips()
                with self.assertRaisesRegex(RuntimeError, "changed during validation"):
                    sync.publish(self.client, self.directory)
                self.assertEqual(before, self.tips())

    def test_race_after_remote_check_is_rejected_atomically(self):
        self.advance_upstream()
        self.prepare()
        original_git = sync.git
        raced = False

        def racing_git(root, *args, **kwargs):
            nonlocal raced
            if args[0] == "push" and "--atomic" in args and not raced:
                raced = True
                commit(self.client, "racing-main.txt", "arrived during publication")
                original_git(self.client, "push", "origin", "main")
            return original_git(root, *args, **kwargs)

        with patch.object(sync, "git", side_effect=racing_git):
            with self.assertRaises(subprocess.CalledProcessError):
                sync.publish(self.client, self.directory)
        self.assertEqual(self.adapter, self.tips()["adapter"])
        self.assertEqual(git(self.client, "rev-parse", "main"), self.tips()["main"])

    def test_server_rejection_does_not_partially_publish(self):
        self.advance_upstream()
        self.prepare()
        before = self.tips()
        hook = self.origin / "hooks" / "update"
        hook.write_text('#!/bin/sh\n[ "$1" != "refs/heads/feat/jmgo-chromecast-adapter" ]\n')
        hook.chmod(0o755)
        with self.assertRaises(subprocess.CalledProcessError):
            sync.publish(self.client, self.directory)
        self.assertEqual(before, self.tips())

    def test_bundle_can_be_restored_in_a_fresh_checkout(self):
        self.advance_upstream()
        plan = self.prepare()
        fresh = self.root / "fresh"
        git(self.root, "clone", str(self.origin), str(fresh))
        for key in sync.BRANCHES:
            sync.restore(fresh, self.directory, key)
            self.assertEqual(git(fresh, "rev-parse", plan["branches"][key]["head"]),
                             plan["branches"][key]["head"])

    def test_mismatched_bundle_is_rejected(self):
        self.advance_upstream()
        self.prepare()
        self.change_plan(lambda plan: plan["branches"]["main"].update(head=self.initial))
        with self.assertRaisesRegex(ValueError, "candidate identity"):
            sync.restore(self.client, self.directory, "main")

    def test_invalid_target_is_rejected(self):
        self.prepare()
        self.change_plan(lambda plan: plan["branches"]["adapter"].update(branch="unexpected"))
        with self.assertRaises(ValueError):
            sync.publish(self.client, self.directory)

    def test_candidate_cannot_discard_existing_commits(self):
        self.prepare()
        older = self.root / "older"
        git(self.root, "clone", str(self.origin), str(older))
        git(older, "checkout", "--detach", self.initial)
        git(older, "bundle", "create", str(self.directory / "main.bundle"), "HEAD")
        self.change_plan(lambda plan: plan["branches"]["main"].update(
            head=self.initial, changed=True))
        with self.assertRaisesRegex(ValueError, "discard existing history"):
            sync.publish(self.client, self.directory)
        self.assertEqual({"main": self.main, "adapter": self.adapter}, self.tips())

    def test_candidate_cannot_drop_the_expected_upstream(self):
        self.advance_upstream()
        self.prepare()
        self.change_plan(lambda plan: plan.update(upstream="f" * 40))
        with self.assertRaises((ValueError, RuntimeError)):
            sync.publish(self.client, self.directory)
        self.assertEqual({"main": self.main, "adapter": self.adapter}, self.tips())

    def test_repository_ci_classification_retains_product_gate(self):
        classifier = SCRIPTS / "verify-release-control-plane-diff.sh"
        baseline = git(self.client, "rev-parse", "HEAD")
        commit(self.client, "scripts/sync-upstream.py", "repository automation")
        head = git(self.client, "rev-parse", "HEAD")
        env = {**os.environ, "REPOSITORY_ROOT": str(self.client)}

        def classify():
            result = subprocess.run(["bash", str(classifier), "--classify", baseline, "HEAD"],
                                    env=env, check=True, capture_output=True, text=True)
            return dict(line.split("=", 1) for line in result.stdout.splitlines())

        result = classify()
        self.assertEqual(result["repository_only"], "true")
        self.assertEqual(result["product_change"], "false")
        commit(self.client, "Sources/RemoteMic/Example.swift", "product change")
        result = classify()
        self.assertEqual(result["repository_only"], "false")
        self.assertEqual(result["product_change"], "true")
        self.assertNotEqual(head, git(self.client, "rev-parse", "HEAD"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
