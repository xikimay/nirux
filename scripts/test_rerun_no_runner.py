"""Tests of rerun-no-runner.sh against a gh that answers what GitHub answered on real runs."""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "rerun-no-runner.sh"
SHA = "dc21d9d19" + "0" * 31
CAPACITY = ("notice", "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.")
NO_RUNNER = ("failure", "The job was not acquired by Runner of type hosted even after multiple attempts")

# gh api: the answer of the endpoint in answers.json, through --jq; a POST is written down, or refused.
GH = '''#!/usr/bin/python3
import json, subprocess, sys
from pathlib import Path
here = Path(__file__).resolve().parent
arguments = sys.argv[1:]
path = next(a for a in arguments if a.startswith("repos/")).replace("repos/{owner}/{repo}/", "").split("?")[0]
answers = json.loads((here / "answers.json").read_text())
if "POST" in arguments:
    if "refusal" in answers:
        (here / "answers.json").write_text(json.dumps({**answers, **answers["refusal"]}))
        sys.exit("gh: This workflow is already running (HTTP 403)")
    (here / "sent").write_text(path)
    sys.exit()
if path not in answers:
    sys.exit("gh: Not Found (HTTP 404) " + path)
jq = ["jq", "-r", arguments[arguments.index("--jq") + 1]] if "--jq" in arguments else ["cat"]
sys.exit(subprocess.run(jq, input=json.dumps(answers[path]), text=True).returncode)
'''


def job(name, conclusion, *annotations, steps=0, runner=""):
    return {"name": name, "conclusion": conclusion, "steps": [{}] * steps, "runner_id": 1000019601 if runner else 0,
            "runner_name": runner, "annotations": annotations}


STARVED = job("test (selected)", "cancelled", NO_RUNNER, CAPACITY)
RAN = {"steps": 18, "runner": "GitHub Actions 1000019601"}


class RerunNoRunnerTests(unittest.TestCase):
    def run_script(self, *options, workflow="tests.yml", branch="feat/x", event="pull_request", attempt=1, jobs=(STARVED,),
                   latest=None, runs=(), pulls=(("open", SHA),), trains=(), at_head=("feat/x",), **answers):
        """Its exit status, what it said, and whether it asked for the rerun."""
        run = {"id": 7, "name": workflow, "path": ".github/workflows/" + workflow, "event": event, "head_branch": branch,
               "head_sha": SHA, "head_repository": {"owner": {"login": "xikimay"}}}
        world = {
            f"actions/runs/7/attempts/{attempt}": run,
            f"actions/runs/7/attempts/{attempt}/jobs": {"jobs": [{**j, "id": i} for i, j in enumerate(jobs)]},
            "actions/runs/7": {"run_attempt": latest or attempt},
            f"actions/workflows/{workflow}/runs": {"workflow_runs": [{"id": 7, "conclusion": "failure"}, *runs]},
            "pulls": [{"state": state, "head": {"ref": branch, "sha": sha}} for state, sha in pulls]
            + [{"state": "open", "head": {"ref": "nirux-train/1", "sha": train}} for train, _ in trains],
            f"commits/{SHA}/branches-where-head": [{"name": name} for name in at_head],
            **{f"check-runs/{i}/annotations": [{"annotation_level": level, "message": text} for level, text in j["annotations"]]
               for i, j in enumerate(jobs)},
            **{f"compare/{SHA}...{train}": {"status": status} for train, status in trains},
            **answers,
        }
        with tempfile.TemporaryDirectory() as folder:
            gh = Path(folder) / "gh"
            gh.write_text(GH)
            gh.chmod(0o755)
            (gh.parent / "answers.json").write_text(json.dumps(world))
            done = subprocess.run([str(SCRIPT), *options, "7", str(attempt)], capture_output=True, text=True, timeout=60,
                                  env={**os.environ, "PATH": f"{folder}:{os.environ['PATH']}"})
            sent = gh.parent / "sent"
            return done.returncode, done.stdout, sent.exists() and sent.read_text() == "actions/runs/7/rerun-failed-jobs"

    def assert_left(self, why, *options, **world):
        status, said, sent = self.run_script(*options, **world)
        self.assertEqual((status, sent), (0, False), said)
        self.assertIn(why, said)

    def assert_run_again(self, **world):
        status, said, sent = self.run_script(**world)
        self.assertEqual((status, sent), (0, True), said)
        return said

    def test_a_job_without_a_runner_runs_again_five_times_at_most(self):
        self.assertIn("rerun 1 of 5", self.assert_run_again(jobs=[job("riders", "skipped"), STARVED]))
        self.assertIn("rerun 5 of 5", self.assert_run_again(attempt=5))
        self.assert_left("5 reruns got no runner", attempt=6)

    def test_any_other_end_is_left(self):
        by_hand = ("failure", "The run was canceled by @xikimay.")
        by_push = ("failure", "Canceling since a higher priority waiting request for tests-refs/pull/1373/merge exists")
        by_train = ("failure", "The run was canceled by @github-actions[bot].")
        failed = job("test (selected)", "failure", ("failure", "Process completed with exit code 1."), **RAN)
        for almost in ({"conclusion": "failure"}, {"steps": [{}]}, {"runner_id": 5}, {"runner_name": "GitHub Actions 5"}):
            with self.subTest(almost):
                self.assert_left("failed or got a runner", jobs=[{**STARVED, **almost}])
        for why, jobs in {
            "canceled by @xikimay": [job("gate", "cancelled", by_hand)],
            "higher priority waiting request": [job("test (selected)", "cancelled", by_push, CAPACITY)],
            "canceled by @github-actions[bot]": [job("test (selected)", "cancelled", by_train)],
            '"other" failed or got a runner': [STARVED, {**failed, "name": "other"}],
            "cancelled for another reason": [job("test (selected)", "cancelled", CAPACITY, ("notice", NO_RUNNER[1]))],
            "every job passed": [job("test (selected)", "success", **RAN)],
        }.items():
            with self.subTest(why):
                self.assert_left(why, jobs=jobs)

    def test_a_run_nobody_waits_for_is_left(self):
        for why, world in {
            "attempt 2 already started": {"latest": 2},
            "run 8 replaced it": {"runs": [{"id": 8, "conclusion": None}]},
            "no pull request is at this commit": {"pulls": [("open", "a" * 40)]},
            "merged or closed": {"pulls": [("closed", SHA)]},
            "a merge train tests this commit": {"trains": [("b" * 40, "diverged"), ("c" * 40, "ahead")]},
        }.items():
            with self.subTest(why):
                self.assert_left(why, **world)
        self.assert_run_again(trains=[("b" * 40, "diverged")], runs=[{"id": 6, "conclusion": "failure"}, {"id": 8, "conclusion": "skipped"}])

    def test_a_flake_gate_needs_no_pull_request(self):
        gate = {"workflow": "flake-gate.yml", "event": "workflow_dispatch"}
        # Another gate on the commit repeats other classes.
        self.assert_run_again(**gate, pulls=[], runs=[{"id": 8, "conclusion": "success"}])
        self.assert_left("feat/x isn't at this commit", **gate, pulls=[], at_head=["feat/x-2"])
        self.assert_left("merged or closed", **gate, pulls=[("closed", SHA)])

    def test_trains_and_other_workflows_are_never_run_again(self):
        self.assert_left("the merge queue runs its trains", branch="nirux-train/2026-12-26-215546")
        self.assert_left("neither Tests nor Flake gate", workflow="nightly.yml", branch="main", event="push")

    def test_a_refused_rerun_fails_unless_someone_else_sent_it(self):
        self.assert_left("attempt 2 started meanwhile", refusal={"actions/runs/7": {"run_attempt": 2}})
        self.assertEqual(self.run_script(refusal={})[0], 1)

    def test_a_dry_run_sends_nothing(self):
        self.assert_left("Would run again: rerun 1 of 5", "--dry-run")


if __name__ == "__main__":
    unittest.main()
