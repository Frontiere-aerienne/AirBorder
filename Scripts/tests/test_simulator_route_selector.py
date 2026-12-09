# PROCEDURAL: Checks the real launch script's route arguments without booting a device.
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class SimulatorRouteSelectorTests(unittest.TestCase):
    def launch(self, route=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            scripts.mkdir()
            source = Path(__file__).resolve().parents[1] / "run-simulator.sh"
            shutil.copy2(source, scripts / source.name)
            build = scripts / "build.sh"
            build.write_text("#!/bin/sh\nexit 0\n")
            build.chmod(0o755)
            (root / "build/DerivedData/Build/Products/Debug-iphonesimulator/AirBorder.app").mkdir(parents=True)
            binaries = root / "bin"
            binaries.mkdir()
            # Isolate external services while exercising argument assembly in the
            # actual shell script, rather than duplicating its case statement.
            xcrun = binaries / "xcrun"
            xcrun.write_text(
                "#!/usr/bin/env python3\nimport json, os, sys\n"
                "if sys.argv[1:4] == ['simctl', 'list', 'devices']:\n"
                " print('    Route Test Phone (TEST-UDID) (Shutdown)')\n"
                "elif sys.argv[1:3] == ['simctl', 'launch']:\n"
                " with open(os.environ['LAUNCH_LOG'], 'w') as log: json.dump(sys.argv[1:], log)\n"
            )
            xcrun.chmod(0o755)
            curl = binaries / "curl"
            curl.write_text("#!/bin/sh\nexit 0\n")
            curl.chmod(0o755)
            log = root / "launch.json"
            env = dict(os.environ, PATH=str(binaries) + os.pathsep + os.environ['PATH'],
                       SIMULATOR_NAME="Route Test Phone", LAUNCH_LOG=str(log))
            env.pop("TERMINAL_REPLAY_ROUTE", None)
            if route is not None:
                env["TERMINAL_REPLAY_ROUTE"] = route
            result = subprocess.run(["bash", str(scripts / source.name), "ar-external"],
                                    env=env, capture_output=True, text=True)
            args = json.loads(log.read_text()) if log.exists() else None
            return result, args

    def test_defaults_to_gate_and_forwards_each_supported_route(self):
        for selected in [None, "gate", "observation-deck", "narita", "narita-rail"]:
            with self.subTest(route=selected):
                result, args = self.launch(selected)
                self.assertEqual(result.returncode, 0, result.stderr)
                index = args.index("--qa-terminal-route")
                self.assertEqual(args[index + 1], selected or "gate")
                self.assertEqual(args[args.index("-gateUpdate") + 1], "off")

    def test_invalid_route_is_rejected_without_launching_the_app(self):
        result, args = self.launch("unknown-terminal")
        self.assertEqual(result.returncode, 64)
        self.assertIn("Choose gate, observation-deck, narita, or narita-rail", result.stderr)
        self.assertIsNone(args)


if __name__ == "__main__":
    unittest.main()
