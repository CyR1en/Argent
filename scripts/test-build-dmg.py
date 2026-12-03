#!/usr/bin/env python3
"""Run the disk image script with fake tools and a disposable package tree."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


def fake_tool(tool, args):
    root = Path(os.environ["DMG_TEST_ROOT"])
    case = os.environ["DMG_TEST_CASE"]
    journal = root / "events"

    def record(event):
        with journal.open("a") as stream:
            print(event, file=stream)

    def lose_mount(mount):
        shutil.rmtree(mount / "Argent.app")
        (mount / ".mounted").unlink()

    if tool == "hdiutil":
        action, *options = args
        if action == "verify":
            return 0
        if action == "attach":
            first = "attach" not in journal.read_text().splitlines()
            record("attach")
            if case == "attach-fails":
                return 9
            mount = Path(options[options.index("-mountpoint") + 1])
            assert "-readonly" in options and mount.is_relative_to(root / "tmp")
            assert not (mount / ".mounted").exists(), "already mounted"
            (mount / "Argent.app").mkdir()
            (mount / ".mounted").touch()
            if case == "always-lost" or (first and case == "before-validate"):
                lose_mount(mount)
                mount.rmdir()
            return 0
        assert action == "detach", args
        mount = Path(options[-1])
        forced = "-force" in options
        record("force-detach" if forced else "detach")
        if not (mount / ".mounted").exists():
            return 1
        if case == "busy-detach" and not forced:
            return 16
        lose_mount(mount)
        return int(case == "during-detach")
    if tool == "mktemp":
        assert args == ["-d"], args
        print(tempfile.mkdtemp(dir=root / "tmp"))
        return 0
    if tool == "stat":
        assert args[:-1] == ["-f", "%d"], args
        path = Path(args[-1])
        if not path.is_dir():
            return 1
        print(2 if (path / ".mounted").exists() else 1)
        return 0
    if tool == "python":
        assert args[0] == "scripts/agent-gates/host-standins/check-bundle.py", args
        os.execvp("check-bundle.py", ["check-bundle.py", *args[1:]])
    if tool in {"xcrun", "check-bundle.py"}:
        validate = tool == "xcrun"
        if validate:
            assert args[:2] == ["stapler", "validate"], args
            app = Path(args[2])
        else:
            app = Path(args[0])
            assert args[1:] == ["--fresh", "--require-developer-id"], args
        record("validate" if validate else "check")
        mount = app.parent
        assert mount.is_relative_to(root / "tmp"), "read a bundle outside the mounted image"
        if not app.is_dir():
            return 1
        first = journal.read_text().splitlines().count("attach") == 1
        if first and validate and case in {"between-checks", "during-validate"}:
            lose_mount(mount)
            return int(case == "during-validate")
        if first and not validate and case in {"during-check", "before-detach"}:
            lose_mount(mount)
            return int(case == "during-check")
        if case == "intact-bad-staple" and validate:
            print("fake failure: invalid staple", file=sys.stderr)
            return 8
        if case == "intact-check-failure" and not validate:
            print("fake failure: No such file or directory", file=sys.stderr)
            return 7
        return 0
    if tool == "codesign" and args[:1] == ["-dvv"]:
        print("Authority=Developer ID Application: Fake\nTimestamp=fake", file=sys.stderr)
    elif tool == "sign-identity.sh":
        print("Developer ID Application: Fake")
    elif tool == "plutil":
        print("test")
    elif tool == "dmgbuild":
        Path(args[-1]).touch()
    else:
        assert tool in {"codesign", "sign-app.sh", "notarize.sh", "spctl", "xattr", "sleep"}, tool
    return 0


class DiskImageCheck(unittest.TestCase):
    def run_case(self, case, status, events, message="", detach=None):
        with tempfile.TemporaryDirectory(prefix="argent-dmg-test-") as directory:
            root = Path(directory).resolve()
            for folder in ("bin", "tmp", "scripts/dmg", "build/Argent.app", "build/dmg/.venv/bin"):
                (root / folder).mkdir(parents=True)
            subject = root / "scripts/build-dmg.sh"
            shutil.copyfile(SUBJECT, subject)
            journal = root / "events"
            journal.touch()
            venv = root / "build/dmg/.venv"
            lock = "scripts/dmg/requirements.lock"
            (root / lock).touch()
            (venv / ".lock").write_bytes(subprocess.check_output(["shasum", "-a", "256", lock], cwd=root))

            tools = Path(__file__).resolve()
            for tool in ("hdiutil", "stat", "mktemp", "xcrun", "check-bundle.py",
                         "codesign", "spctl", "xattr", "sleep", "plutil"):
                (root / "bin" / tool).symlink_to(tools)
            for tool in ("sign-identity.sh", "sign-app.sh", "notarize.sh"):
                (root / "scripts" / tool).symlink_to(tools)
            for tool in ("dmgbuild", "python"):
                (venv / "bin" / tool).symlink_to(tools)

            env = os.environ | {
                "DMG_TEST_ROOT": str(root),
                "DMG_TEST_CASE": case,
                "TMPDIR": str(root / "tmp"),
                "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
            }
            result = subprocess.run(["/bin/zsh", subject, "--skip-build", "--notarize", "--fresh-agents"],
                                    env=env, text=True, capture_output=True, timeout=15)
            observed = journal.read_text().splitlines()
            leftover = list((root / "tmp").iterdir())
            evidence = f"{case}: exit={result.returncode} events={observed} leftover={leftover}\n{result.stderr}"
            self.assertEqual(result.returncode, status, evidence)
            self.assertEqual([event for event in observed if "detach" not in event], events.split(), evidence)
            if detach is not None:
                self.assertEqual([event for event in observed if "detach" in event], detach.split(), evidence)
            self.assertFalse(leftover, evidence)
            self.assertIn(message, result.stderr, evidence)
            print(evidence.rstrip(), flush=True)

    def test_mount_losses(self):
        for case, events, phase in (
            ("before-validate", "attach attach validate check", "before staple validation"),
            ("between-checks", "attach validate attach validate check", "before the MCP bundle check"),
            ("during-validate", "attach validate attach validate check", "during staple validation"),
            ("during-check", "attach validate check attach validate check", "during the MCP bundle check"),
        ):
            with self.subTest(case=case):
                self.run_case(case, 0, events, f"Mount disappeared {phase}", "detach")

    def test_detach(self):
        for case, detach in (("healthy", None), ("before-detach", ""), ("during-detach", "detach")):
            with self.subTest(case=case):
                self.run_case(case, 0, "attach validate check", detach=detach)
        self.run_case("busy-detach", 16, "attach validate check", detach="detach " * 5 + "force-detach")

    def test_failures(self):
        for case, status, events, message, detach in (
            ("intact-check-failure", 7, "attach validate check", "No such file or directory", None),
            ("intact-bad-staple", 8, "attach validate", "invalid staple", None),
            ("attach-fails", 9, "attach", "", None),
            ("always-lost", 1, "attach attach attach", "3 mount attempts", ""),
        ):
            with self.subTest(case=case):
                self.run_case(case, status, events, message, detach)


if __name__ == "__main__":
    invoked_as = Path(sys.argv[0]).name
    if invoked_as != "test-build-dmg.py":
        sys.exit(fake_tool(invoked_as, sys.argv[1:]))
    SUBJECT = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else Path(__file__).with_name("build-dmg.sh")
    unittest.main(verbosity=2)
