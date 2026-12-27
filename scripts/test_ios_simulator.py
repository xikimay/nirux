"""Tests of ios-simulator.sh with a stand-in xcrun: no simulator starts."""
import json
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "ios-simulator.sh"
AIR = "com.apple.CoreSimulator.SimDeviceType.iPhone-Air"
SE = "com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation"

XCRUN = """\
#!/usr/bin/python3 -I
import json, signal, sys
from pathlib import Path
root = Path(__file__).resolve().parent.parent
call = sys.argv[2:]
if signal.alarm(0) == 0:
    sys.exit("no time limit")
with (root / "log").open("a") as log:
    log.write(" ".join(call) + "\\n")
devices = json.loads((root / "devices.json").read_text())
if call[0] == "list":
    print(json.dumps({"devices": {"iOS": devices}}))
elif call[0] == "create":
    devices.append({"name": call[1], "deviceTypeIdentifier": call[2], "udid": "CREATED"})
    (root / "devices.json").write_text(json.dumps(devices))
    print("CREATED")
elif call[0] == "listapps":
    print('{ "com.apple.mobilesafari" = { ApplicationType = System; }; "org.example.last" = { ApplicationType = User; }; }')
"""


class IOSSimulatorTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.addCleanup(self.end_watchers)
        self.tool("xcrun", XCRUN)
        # A watcher's fifteen minutes last until the test writes "wake", or "wake" and its pid.
        self.tool("sleep", '#!/bin/bash\necho "watcher $PPID sleeps $1" >> ~/watchers\n'
                           "until [[ -e ~/wake || -e ~/wake$PPID ]]; do /bin/sleep 0.02; done\n")
        self.devices(("Other Air", AIR, "OTHER"), ("P11 Lead Air", AIR, "GONE"), ("P11 Lead Air", AIR, "KEPT"))
        self.environment = {**os.environ, "PATH": f"{self.root}/bin:{os.environ['PATH']}", "HOME": str(self.root),
                            "NIRUX_SIMULATOR_LOCKS": str(self.root / "locks")}

    def tool(self, name, text):
        file = self.root / "bin" / name
        file.parent.mkdir(exist_ok=True)
        file.write_text(text)
        file.chmod(0o755)

    def devices(self, *devices):
        (self.root / "devices.json").write_text(json.dumps(
            [{"name": name, "deviceTypeIdentifier": model, "udid": udid, "isAvailable": udid != "GONE"} for name, model, udid in devices]))

    def start(self, model, command):
        loan = subprocess.Popen([str(SCRIPT), model, "/bin/bash", "-c", command], cwd=self.root, env=self.environment,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.addCleanup(loan.communicate)
        self.addCleanup(self.signal_group, loan, signal.SIGKILL)
        return loan

    def signal_group(self, loan, number):
        try:
            os.killpg(loan.pid, number)
        except (ProcessLookupError, PermissionError):
            pass

    def lend(self, model, command='echo "command $NIRUX_SIMULATOR" >> log'):
        loan = self.start(model, command)
        loan.communicate(timeout=60)
        return loan

    def lines(self, name):
        file = self.root / name
        return file.read_text().splitlines() if file.exists() else []

    def log(self):
        return self.lines("log")

    def sleeping_watcher(self):
        self.wait_until(lambda: self.lines("watchers"))
        _, pid, _, seconds = self.lines("watchers")[0].split()
        self.assertEqual(seconds, "900")
        return int(pid)

    def end_watchers(self):
        """One for each loan that got as far as the boot."""
        (self.root / "wake").touch()
        loans = sum(line.startswith("bootstatus") for line in self.log())
        self.wait_until(lambda: len(self.lines("watchers")) == loans)
        self.wait_until(lambda: not any(self.runs(int(line.split()[1])) for line in self.lines("watchers")))

    def sleeps(self, watcher):
        return subprocess.run(["pgrep", "-P", str(watcher), "-f", "bin/sleep"], stdout=subprocess.DEVNULL).returncode == 0

    def runs(self, pid):
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False

    def wait_until(self, condition):
        deadline = time.monotonic() + 60
        while not condition():
            self.assertLess(time.monotonic(), deadline, self.log())
            time.sleep(0.02)

    def test_lends_the_kept_device_without_its_last_apps(self):
        self.assertEqual(self.lend("air", 'echo "command $NIRUX_SIMULATOR" >> log; exit 7').returncode, 7)
        self.assertEqual(self.log(), [
            "list -j devices",
            "bootstatus KEPT -b",
            "spawn KEPT launchctl disable user/foreground/com.apple.intelligencetasksd",
            "spawn KEPT launchctl bootout user/foreground/com.apple.intelligencetasksd",
            "listapps KEPT",
            "uninstall KEPT org.example.last",
            "keychain KEPT reset",
            "command KEPT",
        ])

    def test_creates_a_device_only_when_the_model_has_none(self):
        self.assertEqual(self.lend("se").returncode, 0)
        self.assertEqual(self.lend("se").returncode, 0)
        self.assertEqual([line for line in self.log() if line.startswith("create")], [f"create P11 Lead SE {SE}"])
        self.assertEqual(self.log().count("command CREATED"), 2)

    def test_leaves_a_device_of_the_user_alone(self):
        self.devices(("My Air", AIR, "MINE"))
        loan = self.start("air", "echo command >> log")
        self.assertIn('simctl rename MINE "P11 Lead Air"', loan.communicate(timeout=60)[1])
        self.assertEqual(loan.returncode, 1)
        self.assertEqual(self.log(), ["list -j devices"])

    def test_a_second_command_waits_for_the_first_even_if_its_script_is_killed(self):
        first = self.start("air", "trap '' TERM; /bin/sleep 60 >/dev/null 2>&1 & echo first >> log; "
                                  "until [[ -e go ]]; do /bin/sleep 0.02; done; echo done >> log")
        self.wait_until(lambda: "first" in self.log())
        second = self.start("air", "echo second >> log")
        self.assertIn('Waiting for "P11 Lead Air"', second.stderr.readline())
        self.signal_group(first, signal.SIGTERM)
        first.kill()
        first.wait(timeout=60)
        self.assertEqual(self.lend("se").returncode, 0, "the other model is free")
        self.assertNotIn("second", self.log())

        (self.root / "go").touch()
        self.assertEqual(second.wait(timeout=30), 0, "whatever the first left running")
        self.assertLess(self.log().index("done"), self.log().index("second"))

    def test_shuts_down_after_fifteen_idle_minutes_whatever_stops_the_caller(self):
        loan = self.lend("air", "[[ ! -e watchers ]] || exit 1; ! pgrep -P $(ps -o ppid= $PPID) || exit 2")
        self.assertEqual(loan.returncode, 0, "1: the minutes started before the end of the loan, 2: the watcher is a child")
        self.sleeping_watcher()
        self.signal_group(loan, signal.SIGTERM)
        self.end_watchers()
        self.assertEqual(self.log()[-1], "shutdown KEPT")

    def test_stays_on_when_lent_since(self):
        self.lend("air")
        self.sleeping_watcher()
        (self.root / "locks/air").touch()
        self.end_watchers()
        self.assertNotIn("shutdown KEPT", self.log())

    def test_stays_on_during_a_loan(self):
        self.lend("air")
        watcher = self.sleeping_watcher()
        loan = self.start("air", "echo lent >> log; /bin/sleep 60")
        self.wait_until(lambda: "lent" in self.log())
        (self.root / f"wake{watcher}").touch()
        self.wait_until(lambda: not self.sleeps(watcher))
        self.assertTrue(self.runs(watcher), "it waits for the end of the loan")
        self.signal_group(loan, signal.SIGKILL)
        self.wait_until(lambda: not self.runs(watcher))
        self.assertNotIn("shutdown KEPT", self.log(), "the loan's own watcher has its fifteen minutes")

    def test_refuses_an_unknown_model_or_no_command(self):
        for arguments in (["pro", "true"], ["air"], []):
            result = subprocess.run([str(SCRIPT), *arguments], env=self.environment, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 64)
            self.assertIn("usage:", result.stderr)
        self.assertEqual(self.log(), [])

    def test_refuses_a_loan_inside_a_loan(self):
        self.assertEqual(self.lend("air", f"{SCRIPT} air true").returncode, 64)


if __name__ == "__main__":
    unittest.main()
