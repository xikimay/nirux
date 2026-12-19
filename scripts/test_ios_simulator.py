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
import json, sys
from pathlib import Path
root = Path(__file__).resolve().parent.parent
call = sys.argv[2:]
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
        self.tool("xcrun", XCRUN)
        # The wait before a shutdown: it ends at once, without one.
        self.tool("sleep", "#!/bin/bash\nexit 1\n")
        self.devices(("Other Air", AIR, "OTHER"), ("P11 Lead Air", AIR, "KEPT"))
        self.environment = {**os.environ, "PATH": f"{self.root}/bin:{os.environ['PATH']}", "HOME": str(self.root),
                            "NIRUX_SIMULATOR_LOCKS": str(self.root / "locks")}

    def tool(self, name, text):
        file = self.root / "bin" / name
        file.parent.mkdir(exist_ok=True)
        file.write_text(text)
        file.chmod(0o755)

    def devices(self, *devices):
        (self.root / "devices.json").write_text(json.dumps(
            [{"name": name, "deviceTypeIdentifier": model, "udid": udid} for name, model, udid in devices]))

    def start(self, model, command):
        loan = subprocess.Popen([str(SCRIPT), model, "/bin/bash", "-c", command], cwd=self.root, env=self.environment,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.addCleanup(loan.communicate)
        self.addCleanup(self.signal, loan, signal.SIGKILL)
        return loan

    def signal(self, loan, number):
        """Whether a process of the loan, its wait for the shutdown included, got the signal."""
        try:
            os.killpg(loan.pid, number)
            return True
        except (ProcessLookupError, PermissionError):
            return False

    def lend(self, model, command='echo "command $NIRUX_SIMULATOR" >> log'):
        loan = self.start(model, command)
        loan.communicate(timeout=60)
        self.wait_until(lambda: not self.signal(loan, 0))
        return loan.returncode

    def log(self):
        log = self.root / "log"
        return log.read_text().splitlines() if log.exists() else []

    def wait_until(self, condition):
        deadline = time.monotonic() + 60
        while not condition():
            self.assertLess(time.monotonic(), deadline, self.log())
            time.sleep(0.02)

    def test_lends_the_kept_device_without_its_last_apps(self):
        self.assertEqual(self.lend("air"), 0)
        self.assertEqual(self.log(), [
            "list -j devices available",
            "bootstatus KEPT -b",
            "spawn KEPT launchctl disable user/foreground/com.apple.intelligencetasksd",
            "spawn KEPT launchctl bootout user/foreground/com.apple.intelligencetasksd",
            "listapps KEPT",
            "uninstall KEPT org.example.last",
            "keychain KEPT reset",
            "command KEPT",
        ])

    def test_creates_a_device_only_when_the_model_has_none(self):
        self.assertEqual(self.lend("se"), 0)
        self.assertEqual(self.lend("se"), 0)
        self.assertEqual([line for line in self.log() if line.startswith("create")], [f"create P11 Lead SE {SE}"])
        self.assertEqual(self.log().count("command CREATED"), 2)

        self.devices(("Other Air", AIR, "OTHER"))
        self.assertEqual(self.lend("air"), 0)
        self.assertEqual(self.log()[-1], "command OTHER")

    def test_a_second_command_waits_for_the_first_even_if_its_script_is_killed(self):
        first = self.start("air", "/bin/sleep 60 >/dev/null 2>&1 & kill -TERM $PPID; echo first >> log; "
                                  "until [[ -e go ]]; do /bin/sleep 0.02; done; echo done >> log")
        self.wait_until(lambda: "first" in self.log())
        second = self.start("air", "echo second >> log")
        self.assertIn("Waiting for the air simulator", second.stderr.readline())
        self.assertEqual(self.lend("se"), 0, "the other model is free")
        self.assertNotIn("second", self.log())

        (self.root / "go").touch()
        self.assertEqual((first.wait(timeout=60), second.wait(timeout=30)), (1, 0), "whatever the first left running")
        self.assertLess(self.log().index("done"), self.log().index("second"))

    def test_shuts_down_only_after_fifteen_idle_minutes(self):
        self.tool("sleep", '#!/bin/bash\necho "slept $1" >> ~/log\n')
        lock = self.root / "locks/air"
        lock.parent.mkdir()
        lock.touch()
        os.utime(lock, (0, 0))
        self.assertEqual(self.lend("air", "exit 7"), 7, "the command's own status")
        self.assertEqual(self.log()[-1], "slept 900", "a loan ended since: the device stays on")

        self.tool("sleep", '#!/bin/bash\ntouch -t 202601010000 ~/locks/air\n')
        self.assertEqual(self.lend("air"), 0)
        self.assertEqual(self.log()[-1], "shutdown KEPT")

    def test_refuses_an_unknown_model_or_no_command(self):
        for arguments in (["pro", "true"], ["air"], []):
            result = subprocess.run([str(SCRIPT), *arguments], env=self.environment, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 64)
            self.assertIn("usage:", result.stderr)
        self.assertEqual(self.log(), [])


if __name__ == "__main__":
    unittest.main()
