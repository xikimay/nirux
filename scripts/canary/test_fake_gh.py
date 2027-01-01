import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


class FakeGhTests(unittest.TestCase):
    """fake_gh.py as the copy runs it: <run>/agents/gh, its world in <run>/github/world.json."""

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        run = Path(self.folder.name)
        (run / "agents").mkdir()
        (run / "github").mkdir()
        self.gh = run / "agents/gh"
        shutil.copyfile(HERE / "fake_gh.py", self.gh)
        self.gh.chmod(0o755)
        self.world = run / "github/world.json"
        self.world.write_text(json.dumps({"repository": "acme/widgets", "mainTip": "m", "pullRequests": [
            {"number": 1, "title": "Alpha", "headRefName": "canary-alpha", "headRefOid": "a", "state": "OPEN", "checks": "success",
             "createdAt": "2026-01-01T00:00:00Z"},
            {"number": 2, "title": "Beta", "headRefName": "canary-beta", "headRefOid": "b", "state": "OPEN", "checks": "pending",
             "createdAt": "2026-01-01T00:00:00Z"}]}))

    def tearDown(self):
        self.folder.cleanup()

    def gh_json(self, *args):
        result = subprocess.run([str(self.gh), *args], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_pull_requests_as_the_sidebar_and_the_board_ask_for_them(self):
        self.assertEqual(self.gh_json("pr", "list", "--head", "canary-alpha", "--state", "open", "--json", "number,state,headRefOid"),
                         [{"number": 1, "state": "OPEN", "headRefOid": "a"}])
        self.assertEqual(self.gh_json("pr", "list", "--head=canary-beta", "--state", "all", "--json", "number")[0]["number"], 2)
        board = self.gh_json("pr", "list", "--repo", "github.com/acme/widgets", "--state", "open", "--json",
                             "number,url,mergeStateStatus,statusCheckRollup,headRepository,headRepositoryOwner")
        self.assertEqual([(p["number"], p["mergeStateStatus"], p["statusCheckRollup"][0]["status"]) for p in board],
                         [(1, "CLEAN", "COMPLETED"), (2, "BLOCKED", "IN_PROGRESS")])
        self.assertEqual(board[0]["url"], "https://github.com/acme/widgets/pull/1")
        self.assertEqual((board[0]["headRepositoryOwner"], board[0]["headRepository"]), ({"login": "acme"}, {"name": "widgets"}))
        self.assertEqual(self.gh_json("pr", "view", "https://github.com/acme/widgets/pull/2", "--json", "title")["title"], "Beta")
        self.assertEqual(self.gh_json("run", "list", "--json", "databaseId"), [])
        calls = [json.loads(line) for line in self.world.with_name("calls.jsonl").read_text().splitlines()]
        self.assertEqual([(c["args"][:2], c["status"]) for c in calls][:2], [(["pr", "list"], 0), (["pr", "list"], 0)])

    def test_product_follows_an_archived_pull_and_its_head_with_the_quota(self):
        def query(selection, flag, value):
            return self.gh_json("api", "graphql", "--hostname", "github.com", "-f", "owner=acme", "-f", "name=widgets",
                                "-f", "query=query { rateLimit { remaining resetAt } repository { " + selection + " } }", flag, value)["data"]
        subprocess.run([self.gh, "pr", "merge", "2"], check=True, capture_output=True, timeout=10)
        response = query("pullRequest(number: $number) { state headRefOid }", "-F", "number=2")
        self.assertEqual(response["rateLimit"]["remaining"], 4999)
        pull = response["repository"]["pullRequest"]
        self.assertEqual(pull["state"], "MERGED")
        selection = "object(oid: $oid) { ... on Commit { checkSuites(first: 50) { nodes { id } } } }"
        checks = query(selection, "-f", "oid=" + pull["headRefOid"])
        self.assertIn("resetAt", checks["rateLimit"])
        suite = checks["repository"]["object"]["checkSuites"]["nodes"][0]
        self.assertEqual(suite["checkRuns"]["nodes"][0]["status"], "IN_PROGRESS")
        world = json.loads(self.world.read_text())
        world["pullRequests"][1]["checks"] = "none"
        self.world.write_text(json.dumps(world))
        empty = query(selection, "-f", "oid=" + pull["headRefOid"])
        self.assertEqual(empty["repository"]["object"]["checkSuites"]["nodes"], [])

    def test_it_can_reach_neither_the_network_nor_a_real_gh(self):
        # Its world file is all it reads; explore.sb confines it besides (no network, no home folder).
        source = (HERE / "fake_gh.py").read_text()
        imported = {line.split()[1].split(".")[0] for line in source.splitlines() if line.startswith(("import ", "from "))}
        self.assertEqual(imported - {"fcntl", "json", "os", "pathlib", "sys", "tempfile", "time"}, set())
        for forbidden in ("/opt/homebrew", "/usr/local/bin", ".config/gh", "GH_TOKEN", "GITHUB_TOKEN", "hosts.yml"):
            self.assertNotIn(forbidden, source)

    def test_a_close_is_not_a_retarget_and_disabling_auto_merge_merges_nothing(self):
        def run(*args):
            return subprocess.run([str(self.gh), *args], capture_output=True, text=True, timeout=10)
        self.assertEqual(run("api", "--method", "PATCH", "repos/acme/widgets/pulls/1", "-f", "state=closed").returncode, 0)
        self.assertEqual(run("pr", "merge", "2", "--disable-auto").returncode, 0)
        pulls = {p["number"]: p for p in json.loads(self.world.read_text())["pullRequests"]}
        self.assertEqual((pulls[1]["state"], pulls[1].get("baseRefName", "main")), ("CLOSED", "main"))
        self.assertEqual(pulls[2]["state"], "OPEN")

    def test_what_it_cant_serve_answers_as_gh_would_and_every_call_is_logged(self):
        for args, message in [(["pr", "view", "9", "--json", "number"], "Could not resolve to a PullRequest with the number of 9"),
                              (["pr", "view", "--json", "number"], "argument required"),
                              (["api", "--method", "PATCH", "repos/acme/widgets/pulls/1"], "isn't faked")]:
            result = subprocess.run([str(self.gh), *args], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1, args)
            self.assertIn(message, result.stderr)
            self.assertNotIn("Traceback", result.stderr)
        calls = [json.loads(line) for line in self.world.with_name("calls.jsonl").read_text().splitlines()]
        self.assertEqual([c["status"] for c in calls], [1, 1, 1])

    def test_writers_under_the_lock_lose_no_change(self):
        import sys
        import threading
        sys.path.insert(0, str(HERE))
        import fake_gh

        def add(index):
            fake_gh.update(self.world, lambda world: (world.setdefault("seen", []).append(index), True))
        threads = [threading.Thread(target=add, args=(index,)) for index in range(30)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(sorted(json.loads(self.world.read_text())["seen"]), list(range(30)))

    def test_a_merge_and_a_retarget_change_the_world_and_the_rest_is_refused(self):
        merged = subprocess.run([str(self.gh), "pr", "merge", "2", "--squash", "--match-head-commit", "b"], capture_output=True, text=True)
        self.assertEqual(merged.returncode, 0)
        self.assertEqual(self.gh_json("pr", "list", "--state", "merged", "--json", "number"), [{"number": 2}])
        retarget = subprocess.run([str(self.gh), "api", "--hostname", "github.com", "--method", "PATCH",
                                   "repos/acme/widgets/pulls/1", "-f", "base=release", "--jq", ".base.ref"], capture_output=True, text=True)
        self.assertEqual(retarget.stdout.strip(), "release")
        self.assertEqual(json.loads(self.world.read_text())["pullRequests"][0]["baseRefName"], "release")
        self.assertEqual(subprocess.run([str(self.gh), "auth", "status", "--hostname", "github.com"], capture_output=True).returncode, 0)
        for refused in (["api", "graphql", "-f", "query=x"], ["repo", "clone", "acme/widgets"]):
            result = subprocess.run([str(self.gh), *refused], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, refused)
            self.assertIn("isn't faked", result.stderr)


if __name__ == "__main__":
    unittest.main()
