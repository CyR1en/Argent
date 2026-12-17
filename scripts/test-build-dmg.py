#!/usr/bin/env python3

import ast
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest


STAPLE_ATTR = "com.argent.tests.staple"
SUCCESS = "attach copy detach validate check"
MODELS = Path("Contents/Resources/Models")
MODEL_BYTES = 256 * 1024


def make_bundle(app, sign):
    binary = app / "Contents/MacOS/Argent"
    binary.parent.mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "camera.argent.tests.dmg",
        "CFBundleExecutable": "Argent",
    }))
    if sign:
        shutil.copyfile("/usr/bin/true", binary)
        binary.chmod(0o755)
        (app / "Contents/Bridge").symlink_to("MacOS/Argent")
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", app], check=True)
    else:
        binary.write_bytes(b"fixture bridge")
    subprocess.run(["/usr/bin/xattr", "-w", STAPLE_ATTR, "fixture ticket", app], check=True)


def bundle_files(app):
    files = {}
    for entry in app.rglob("*"):
        if entry.is_symlink():
            files[entry.relative_to(app)] = os.readlink(entry)
        elif entry.is_file():
            files[entry.relative_to(app)] = (stat.S_IMODE(entry.stat().st_mode), entry.read_bytes())
    return files


def record_verification_bytes(root, mount):
    temporary = root / "tmp"
    size = sum(entry.stat().st_size for entry in temporary.rglob("*")
               if not entry.is_relative_to(mount) and entry.is_file())
    with (root / "verification-bytes").open("a") as stream:
        print(size, file=stream)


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

    def is_mounted(mount):
        return (mount / ".mounted").exists()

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
            assert not is_mounted(mount), "already mounted"
            app = mount / "Argent.app"
            make_bundle(app, sign=case == "healthy")
            staged_models = root / "build/dmg/stage/Argent.app" / MODELS
            if staged_models.is_dir():
                shutil.copytree(staged_models, app / MODELS)
            (root / "source-mount").write_text(str(mount))
            (mount / ".mounted").touch()
            if case == "always-lost" or (first and case == "before-validate"):
                lose_mount(mount)
                mount.rmdir()
            return 0
        assert action == "detach", args
        mount = Path(options[-1])
        forced = "-force" in options
        record("force-detach" if forced else "detach")
        if not is_mounted(mount):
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
        if case == "before-detach" and is_mounted(path) and "copy" in journal.read_text().splitlines():
            copy_observed = root / "copy-observed"
            if copy_observed.exists():
                lose_mount(path)
            copy_observed.touch()
        print(2 if is_mounted(path) else 1)
        return 0
    if tool == "ditto":
        assert args[:-2] == ["--rsrc", "--extattr", "--acl"], args
        source, copy = map(Path, args[-2:])
        assert is_mounted(source.parent), "the copy source must be the mounted app"
        assert copy.is_relative_to(root / "tmp") and not copy.is_relative_to(source.parent)
        assert not copy.exists(), "a retry must discard the previous copy"
        record("copy")
        first = journal.read_text().splitlines().count("attach") == 1
        if case == "copy-fails-intact":
            return 6
        if first and case == "copy-fails-after-loss":
            copy.mkdir()
            (copy / "partial").touch()
            lose_mount(source.parent)
            return 6
        subprocess.run(["/usr/bin/ditto", *args], check=True)
        assert is_mounted(source.parent) and bundle_files(source) == bundle_files(copy)
        if case == "model-footprint":
            record_verification_bytes(root, source.parent)
        if first and case == "copy-succeeds-after-loss":
            lose_mount(source.parent)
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
            flags = ["--fresh"]
            if os.environ["DMG_TEST_NOTARIZE"] == "1":
                flags.append("--require-developer-id")
            assert args[1:] == flags, args
        record("validate" if validate else "check")
        mount = app.parent
        assert mount.is_relative_to(root / "tmp"), "read a bundle outside the private verification directory"
        if not app.is_dir():
            return 1
        source_mount = Path((root / "source-mount").read_text())
        if case == "model-footprint":
            assert (app / MODELS / "fixture.weights").stat().st_size == MODEL_BYTES
            record_verification_bytes(root, source_mount)
        first = journal.read_text().splitlines().count("attach") == 1
        if first and not validate and case == "before-detach" and is_mounted(source_mount):
            lose_mount(source_mount)
            return 0
        if first and not validate and case in {"failure-then-loss", "success-then-loss"}:
            failed = case == "failure-then-loss"
            if failed:
                print("fake failure: server/discover timed out", file=sys.stderr)
            record("bridge-timed-out" if failed else "bridge-answered")
            if is_mounted(source_mount):
                lose_mount(source_mount)
                record("external-detach")
            return 7 if failed else 0
        if case == "intact-bad-staple" and validate:
            print("fake failure: invalid staple", file=sys.stderr)
            return 8
        if case == "intact-check-failure" and not validate:
            print("fake failure: No such file or directory", file=sys.stderr)
            return 7
        if validate:
            ticket = subprocess.check_output(["/usr/bin/xattr", "-p", STAPLE_ATTR, app], text=True)
            assert ticket.strip() == "fixture ticket"
        elif case == "healthy":
            subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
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
    def run_case(self, case, status, events, message="", *, models=False, strip_models=False):
        with tempfile.TemporaryDirectory(prefix="argent-dmg-test-") as directory:
            root = Path(directory).resolve()
            for folder in ("bin", "tmp", "scripts/dmg", "build/Argent.app", "build/dmg/.venv/bin"):
                (root / folder).mkdir(parents=True)
            subject = root / "scripts/build-dmg.sh"
            shutil.copyfile(SUBJECT, subject)
            if models:
                fixture_models = root / "build/Argent.app" / MODELS
                fixture_models.mkdir(parents=True)
                (fixture_models / "fixture.weights").write_bytes(bytes(range(256)) * (MODEL_BYTES // 256))
            journal = root / "events"
            journal.touch()
            venv = root / "build/dmg/.venv"
            lock = "scripts/dmg/requirements.lock"
            (root / lock).touch()
            (venv / ".lock").write_bytes(subprocess.check_output(["shasum", "-a", "256", lock], cwd=root))

            tools = Path(__file__).resolve()
            for tool in ("hdiutil", "stat", "mktemp", "ditto", "xcrun", "check-bundle.py",
                         "codesign", "spctl", "xattr", "sleep", "plutil"):
                (root / "bin" / tool).symlink_to(tools)
            for tool in ("sign-identity.sh", "sign-app.sh", "notarize.sh"):
                (root / "scripts" / tool).symlink_to(tools)
            for tool in ("dmgbuild", "python"):
                (venv / "bin" / tool).symlink_to(tools)

            notarize = not models or strip_models
            env = os.environ | {
                "DMG_TEST_ROOT": str(root),
                "DMG_TEST_CASE": case,
                "DMG_TEST_NOTARIZE": str(int(notarize)),
                "TMPDIR": str(root / "tmp"),
                "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
            }
            command = ["/bin/zsh", subject, "--skip-build", "--fresh-agents"]
            if notarize:
                command.append("--notarize")
            if strip_models:
                command.append("--no-models")
            result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=30)
            observed = journal.read_text().splitlines()
            leftover = list((root / "tmp").iterdir())
            evidence = f"{case}: exit={result.returncode} events={observed} leftover={leftover}\n{result.stderr}"
            self.assertEqual(result.returncode, status, evidence)
            if case == "model-footprint":
                peak = max(map(int, (root / "verification-bytes").read_text().splitlines()))
                evidence += f"fixture model bytes={MODEL_BYTES}, peak verification bytes outside mount={peak}\n"
                self.assertEqual(peak, 0, evidence)
            self.assertEqual(observed, events.split(), evidence)
            self.assertFalse(leftover, evidence)
            self.assertIn(message, result.stderr, evidence)
            print(evidence.rstrip(), flush=True)

    def test_model_footprint(self):
        self.run_case("model-footprint", 0, "attach check detach", models=True)

    def test_model_failure_on_intact_mount(self):
        self.run_case("intact-check-failure", 7, "attach check force-detach", "No such file or directory", models=True)

    def test_model_mount_losses(self):
        for case, status, events in (
            ("before-validate", 1, "attach"),
            ("failure-then-loss", 7, "attach check bridge-timed-out external-detach"),
            ("success-then-loss", 1, "attach check bridge-answered external-detach"),
        ):
            with self.subTest(case=case):
                self.run_case(case, status, events, "mount disappeared while verifying the app with models", models=True)

    def test_models_removed_from_image(self):
        self.run_case("copy-fails-after-loss", 0, f"attach copy {SUCCESS}", "Mount disappeared while copying",
                      models=True, strip_models=True)

    def test_mount_losses(self):
        self.run_case("before-validate", 0, f"attach {SUCCESS}", "Mount disappeared before copying")
        for case in ("copy-fails-after-loss", "copy-succeeds-after-loss"):
            with self.subTest(case=case):
                self.run_case(case, 0, f"attach copy {SUCCESS}", "Mount disappeared while copying")

    def test_detach(self):
        for case, status, events in (
            ("healthy", 0, SUCCESS),
            ("before-detach", 0, "attach copy validate check"),
            ("during-detach", 0, SUCCESS),
            ("busy-detach", 16, "attach copy " + "detach " * 5 + "force-detach"),
        ):
            with self.subTest(case=case):
                self.run_case(case, status, events)

    def test_verifier_sequences(self):
        with self.subTest(case="failure-then-loss"):
            self.run_case("failure-then-loss", 7, f"{SUCCESS} bridge-timed-out", "server/discover timed out")
        with self.subTest(case="success-then-loss"):
            self.run_case("success-then-loss", 0, f"{SUCCESS} bridge-answered")

    def test_failures(self):
        for case, status, events, message in (
            ("intact-check-failure", 7, SUCCESS, "No such file or directory"),
            ("intact-bad-staple", 8, "attach copy detach validate", "invalid staple"),
            ("copy-fails-intact", 6, "attach copy force-detach", ""),
            ("attach-fails", 9, "attach", ""),
            ("always-lost", 1, "attach attach attach", "3 mount attempts"),
        ):
            with self.subTest(case=case):
                self.run_case(case, status, events, message)


def assigned(path, names):
    found = {}
    for node in ast.parse(path.read_text()).body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1:
            target, value = node.targets[0], node.value
            pairs = zip(target.elts, value.elts) if isinstance(target, ast.Tuple) else [(target, value)]
            found.update({name.id: part for name, part in pairs if isinstance(name, ast.Name) and name.id in names})
    return found


class LayoutCheck(unittest.TestCase):
    def test_icons_sit_on_the_marks_the_background_draws(self):
        root = Path(__file__).resolve().parents[1]
        drawn = assigned(root / "design/dmg/background.py", {"W", "H", "APP", "APPLICATIONS"})
        drawn = {name: ast.literal_eval(value) for name, value in drawn.items()}
        defines = {"app": "/stage/Argent.app", "background": "/background.png"}
        placed = runpy.run_path(str(root / "scripts/dmg/settings.py"), {"defines": defines})
        self.assertEqual(placed["window_rect"][1], (drawn["W"], drawn["H"]))
        self.assertEqual(placed["icon_locations"], {"Argent.app": drawn["APP"], "Applications": drawn["APPLICATIONS"]})


if __name__ == "__main__":
    invoked_as = Path(sys.argv[0]).name
    if invoked_as != "test-build-dmg.py":
        sys.exit(fake_tool(invoked_as, sys.argv[1:]))
    SUBJECT = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else Path(__file__).with_name("build-dmg.sh")
    unittest.main(verbosity=2)
