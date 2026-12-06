"""Advance a prepared checkout to a newer Chromium tag of its branch with tiny Git fixtures."""
import argparse
import contextlib
import fcntl
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

import build_engine
import update_checkout
from replay_gate import check_pin, differences, load_recipe, temporary_index

GIT = ("-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
       "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main")
REAL_PINS = json.loads((build_engine.HERE / "PINS.json").read_text())
GCLIENT = (build_engine.HERE / "checkout.gclient").read_bytes()
DEVELOPER_ARGS = build_engine.engine_args("x64", False)
OFFICIAL_ARGS = build_engine.engine_args("x64", True)
HEADER = "".join(f"line {number}\n" for number in range(1, 30))
OLD_TIME = 1_000_000_000 * 10**9
OBJECT_TIME = 1_500_000_000 * 10**9
FAKE_GCLIENT = """#!/bin/sh
echo "$*" >> "$FIXTURE_GCLIENT_LOG"
if [ "$1" = "$FIXTURE_GCLIENT_FAIL" ]; then exit 1; fi
if [ "$1" = sync ]; then mkdir -p src/third_party/dep && echo "$5" > src/third_party/dep/REVISION; fi
"""
OLD_MOUNTS = {"bark/owned.cc": ("same\n", 0o644), "bark/changed.cc": ("old\n", 0o644),
              "bark/sub/tool": ("run\n", 0o755), "chromium_src/retired.cc": ("retired\n", 0o644)}
NEW_MOUNTS = {"bark/owned.cc": ("same\n", 0o644), "bark/changed.cc": ("new\n", 0o644),
              "bark/sub/tool": ("run\n", 0o755), "chromium_src/added.cc": ("added\n", 0o644)}


def git(path, *args):
    return subprocess.check_output(["git", "-C", str(path), *GIT, *args], text=True)


def version_file(version):
    major, minor, build, patch = version.split(".")
    return f"MAJOR={major}\nMINOR={minor}\nBUILD={build}\nPATCH={patch}\n"


def snapshot(*roots):
    entries = {}
    for root in roots:
        for directory, names, files in os.walk(root):
            for name in (".", *names, *files):
                path = Path(directory, name)
                info = path.lstat()
                if path.is_symlink():
                    content = os.readlink(path)
                elif path.is_file():
                    content = sha256(path.read_bytes()).hexdigest()
                else:
                    content = None
                entries[str(path)] = (info.st_mode, info.st_mtime_ns, info.st_ino, content)
    return entries


class AdvanceTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name).resolve()

    def fixture(self):
        root = Path(tempfile.mkdtemp(dir=self.scratch))
        fx = SimpleNamespace(root=root, upstream=root / "upstream", checkout=root / "checkout",
                             depot_tools=root / "depot_tools", log=root / "gclient.log")
        fx.src = fx.checkout / "src"

        fx.upstream.mkdir()
        git(fx.upstream, "init", "-q")
        git(fx.upstream, "config", "uploadpack.allowAnySHA1InWant", "true")

        def commit(files, version):
            for name, content in {**files, "chrome/VERSION": version_file(version)}.items():
                path = fx.upstream / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)
            git(fx.upstream, "add", ".")
            git(fx.upstream, "commit", "-qm", version)
            return git(fx.upstream, "rev-parse", "HEAD").strip()

        fx.old_pin = commit({".gitignore": "/out/\n/third_party/dep/\n*.pyc\n", "engine.cc": "upstream\n",
                             "header.h": HEADER, "unrelated.cc": "first\n", "third_party/OWNERS": "tracked\n"},
                            "159.0.8154.58")
        fx.new_pin = commit({"unrelated.cc": "second\n",
                             "header.h": HEADER.replace("line 28\n", "line 28 upstream\n")}, "159.0.8154.59")

        fx.depot_tools.mkdir()
        gclient = fx.depot_tools / "gclient"
        gclient.write_text(FAKE_GCLIENT)
        gclient.chmod(0o755)
        git(fx.depot_tools, "init", "-q")
        self.quiet_git(fx.depot_tools)
        git(fx.depot_tools, "add", ".")
        git(fx.depot_tools, "commit", "-qm", "depot_tools")
        fx.tools_pin = git(fx.depot_tools, "rev-parse", "HEAD").strip()

        fx.src.mkdir(parents=True)
        git(fx.src, "init", "-q")
        self.quiet_git(fx.src)
        git(fx.src, "remote", "add", "origin", fx.upstream.as_uri())
        git(fx.src, "-c", "protocol.version=2", "fetch", "-q", "--depth=1", "--no-tags", "origin", fx.old_pin)
        git(fx.src, "checkout", "-q", "--detach", fx.old_pin)
        (fx.checkout / ".gclient").write_bytes(GCLIENT)

        patches = {}
        for name, content in (("engine.cc", "patched\n"), ("header.h", HEADER.replace("line 2\n", "line 2 bark\n"))):
            path = fx.src / name
            original = path.read_text()
            path.write_text(content)
            patches[name] = git(fx.src, "diff", "--no-color", "--no-ext-diff", "--src-prefix=a/",
                                "--dst-prefix=b/", "--", name)
            path.write_text(original)

        def recipe(name, pin, version, mounts):
            path = root / name
            for folder in ("bark", "chromium_src", "patches"):
                (path / folder).mkdir(parents=True)
            for relative, (content, mode) in mounts.items():
                mounted = path / relative
                mounted.parent.mkdir(parents=True, exist_ok=True)
                mounted.write_text(content)
                mounted.chmod(mode)
                os.utime(mounted, ns=(OLD_TIME, OLD_TIME))
            for target, diff in patches.items():
                (path / "patches" / f"{target}.patch").write_text(diff)
            (path / "PINS.json").write_text(json.dumps({**REAL_PINS, "chromium": pin, "depot_tools": fx.tools_pin}))
            (path / "CHROMIUM_VERSION").write_text(version + "\n")
            (path / "checkout.gclient").write_bytes(GCLIENT)
            for arch in ("x64", "arm64"):
                shutil.copy2(build_engine.HERE / f"args-{arch}.gn", path)
            return path

        fx.old = recipe("old", fx.old_pin, "159.0.8154.58", OLD_MOUNTS)
        fx.new = recipe("new", fx.new_pin, "159.0.8154.59", NEW_MOUNTS)

        for relative in OLD_MOUNTS:
            (fx.src / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(fx.old / relative, fx.src / relative)
        subprocess.run(["git", "apply", *sorted((fx.old / "patches").glob("*.patch"))], cwd=fx.src, check=True)
        for relative in (*OLD_MOUNTS, "engine.cc", "header.h"):
            os.utime(fx.src / relative, ns=(OLD_TIME, OLD_TIME))

        for directory, args in (("Barc-x64", DEVELOPER_ARGS), ("Barc-x64-official", OFFICIAL_ARGS)):
            out = fx.src / "out" / directory
            (out / "obj").mkdir(parents=True)
            (out / "args.gn").write_bytes(args)
            (out / "obj/keep.o").write_bytes(b"compiled " + directory.encode())
            if directory.endswith("official"):
                (out / "official-build.json").write_text(json.dumps({"chromium": fx.old_pin}))
            for path in out.rglob("*"):
                os.utime(path, ns=(OBJECT_TIME, OBJECT_TIME))
        fx.outputs = {path: (path.stat().st_ino, path.read_bytes())
                      for path in (fx.src / "out").rglob("*") if path.is_file()}
        return fx

    @staticmethod
    def quiet_git(path):
        # A global core.fsmonitor daemon writes cookie files under .git on every status.
        for key, value in (("core.hooksPath", "/dev/null"), ("core.fsmonitor", "false"),
                           ("core.untrackedCache", "false")):
            git(path, "config", key, value)

    @contextlib.contextmanager
    def engine(self, fx):
        pins = json.loads((fx.new / "PINS.json").read_text())
        mounts = {name: fx.new / name for name in ("bark", "chromium_src")}
        with mock.patch.multiple(build_engine, HERE=fx.new, PATCHES=fx.new / "patches", MOUNTS=mounts,
                                 PINS=pins, budget=mock.DEFAULT, replay=mock.DEFAULT) as mocks:
            mocks["replay"].side_effect = self.replay
            yield

    def replay(self, src):
        check_pin(src, build_engine.HERE)
        with temporary_index(src) as index_git:
            load_recipe(index_git, build_engine.HERE)
            changes = differences(index_git)
        if changes:
            raise ValueError(f"fixture replay differs: {sorted(changes)}")

    def advance(self, fx, revision="bark-old", dry_run=False, **env):
        output = io.StringIO()
        environment = {**os.environ, "FIXTURE_GCLIENT_LOG": str(fx.log), **env}
        with contextlib.redirect_stdout(output):
            build_engine.advance_checkout(fx.checkout, fx.depot_tools, environment, fx.old, revision, 2, dry_run)
        return output.getvalue()

    def stop_at(self, phase):
        record = build_engine.record_advance

        def stop(marker, state):
            record(marker, state)
            if state["phase"] == phase:
                raise InterruptedError(phase)
        return stop

    def assert_untouched(self, fx):
        self.assertEqual(git(fx.src, "rev-parse", "HEAD").strip(), fx.old_pin)
        self.assertFalse((fx.checkout / ".bark-engine-advancing").exists())
        with mock.patch.object(build_engine, "HERE", fx.old):
            self.replay(fx.src)
        for path, (inode, data) in fx.outputs.items():
            self.assertEqual((path.stat().st_ino, path.read_bytes()), (inode, data))

    def assert_advanced(self, fx):
        self.assertEqual(git(fx.src, "rev-parse", "HEAD").strip(), fx.new_pin)
        self.assertEqual((fx.src / "chrome/VERSION").read_text(), version_file("159.0.8154.59"))
        self.assertFalse((fx.checkout / ".bark-engine-advancing").exists())
        self.assertFalse((fx.checkout / ".bark-engine-preparing").exists())
        self.replay(fx.src)
        self.assertEqual((fx.src / "bark/changed.cc").read_text(), "new\n")
        self.assertEqual((fx.src / "chromium_src/added.cc").read_text(), "added\n")
        self.assertFalse((fx.src / "chromium_src/retired.cc").exists())
        self.assertTrue(os.access(fx.src / "bark/sub/tool", os.X_OK))
        self.assertEqual((fx.src / "engine.cc").read_text(), "patched\n")
        header = (fx.src / "header.h").read_text()
        self.assertIn("line 2 bark\n", header)
        self.assertIn("line 28 upstream\n", header)
        self.assertEqual((fx.src / "unrelated.cc").read_text(), "second\n")
        self.assertEqual((fx.src / "third_party/dep/REVISION").read_text(), f"src@{fx.new_pin}\n")
        self.assertIn(f"sync --no-history --nohooks --revision src@{fx.new_pin} --jobs 2", fx.log.read_text())
        self.assertIn("runhooks --jobs 2", fx.log.read_text())
        for path, (inode, data) in fx.outputs.items():
            self.assertEqual((path.stat().st_ino, path.read_bytes()), (inode, data))
        for unchanged in ("bark/owned.cc", "bark/sub/tool", "engine.cc"):
            self.assertEqual((fx.src / unchanged).stat().st_mtime_ns, OLD_TIME, unchanged)
        for changed in ("bark/changed.cc", "chromium_src/added.cc", "header.h"):
            self.assertGreater((fx.src / changed).stat().st_mtime_ns, OBJECT_TIME, changed)

    def test_advance_keeps_outputs_and_ends_at_the_new_pin_with_the_new_recipe(self):
        fx = self.fixture()
        with self.engine(fx):
            self.advance(fx)
            self.assert_advanced(fx)
            for official, directory in ((False, "Barc-x64"), (True, "Barc-x64-official")):
                output = io.StringIO()
                args = argparse.Namespace(arch="x64", official=official, dry_run=True, jobs=2, macos_sdk=None)
                with contextlib.redirect_stdout(output):
                    build_engine.build(fx.checkout, fx.depot_tools, {}, args)
                self.assertIn(f"gn gen out/{directory}", output.getvalue())
            self.assert_advanced(fx)

    def test_dry_run_prints_the_plan_and_writes_nothing(self):
        fx = self.fixture()
        roots = (fx.checkout, fx.depot_tools, fx.upstream)
        with self.engine(fx):
            before = snapshot(*roots)
            plan = self.advance(fx, dry_run=True)
            self.assertEqual(snapshot(*roots), before)
            self.assertIn(f"fetch --depth=1 --no-tags origin {fx.new_pin}", plan)
            self.assertIn(f"checkout --detach {fx.new_pin}", plan)
            self.assertIn(f"gclient sync --no-history --nohooks --revision src@{fx.new_pin} --jobs 2", plan)
            self.assertIn("gclient runhooks --jobs 2", plan)
            self.assertFalse(fx.log.exists())

            with mock.patch.object(build_engine, "record_advance", side_effect=self.stop_at("sync")):
                with self.assertRaises(InterruptedError):
                    self.advance(fx)
            before = snapshot(*roots)
            plan = self.advance(fx, dry_run=True)
            self.assertEqual(snapshot(*roots), before)
            self.assertIn("sync", plan)
            self.assertNotIn("fetch --depth=1", plan)

    def test_refuses_local_edits_before_changing_anything(self):
        edits = {
            "patched file": lambda src: (src / "engine.cc").write_text("patched\nlocal\n"),
            "mounted file": lambda src: (src / "bark/owned.cc").write_text("local\n"),
            "untracked file": lambda src: (src / "notes.txt").write_text("local\n"),
            "ignored file in a mount": lambda src: (src / "bark/cache.pyc").write_bytes(b"local"),
            "staged change": lambda src: git(src, "add", "engine.cc"),
        }
        for label, edit in edits.items():
            fx = self.fixture()
            with self.subTest(edit=label), self.engine(fx):
                edit(fx.src)
                roots = (fx.checkout, fx.depot_tools)
                before = snapshot(*roots)
                with self.assertRaises(ValueError):
                    self.advance(fx)
                self.assertEqual(snapshot(*roots), before)
                self.assertFalse((fx.checkout / ".bark-engine-advancing").exists())

    def test_refuses_a_different_branch_or_upstream_setup(self):
        changes = {
            "branch": ("CHROMIUM_VERSION", lambda path: path.write_text("160.0.8200.1\n"),
                       "different branches. Prepare a fresh checkout"),
            "depot_tools": ("PINS.json", lambda path: path.write_text(path.read_text().replace(
                json.loads(path.read_text())["depot_tools"], "0" * 40)), "depot_tools pin.*fresh checkout"),
            "gclient": ("checkout.gclient", lambda path: path.write_bytes(GCLIENT + b"target_os += ['ios']\n"),
                        "gclient configuration. Prepare a fresh checkout"),
            "unchanged pin": ("PINS.json", lambda path: path.write_text((fx.old / "PINS.json").read_text()), "Use update"),
        }
        for label, (name, change, message) in changes.items():
            fx = self.fixture()
            with self.subTest(change=label):
                change(fx.new / name)
                with self.engine(fx):
                    roots = (fx.checkout, fx.depot_tools)
                    before = snapshot(*roots)
                    with self.assertRaisesRegex(ValueError, message):
                        self.advance(fx)
                    with self.assertRaisesRegex(ValueError, message):
                        self.advance(fx, dry_run=True)
                    self.assertEqual(snapshot(*roots), before)
                    self.assert_untouched(fx)

    def test_refuses_while_a_build_or_a_preparation_is_unfinished(self):
        fx = self.fixture()
        with self.engine(fx):
            lock = fx.src / "out/Barc-x64/.siso_lock"
            lock.touch()
            with lock.open() as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                with self.assertRaisesRegex(ValueError, "build is running"):
                    self.advance(fx)
            (fx.checkout / ".bark-engine-preparing").write_text("digest")
            with self.assertRaisesRegex(ValueError, "prepare"):
                self.advance(fx)
            (fx.checkout / ".bark-engine-preparing").unlink()
            self.assert_untouched(fx)
            self.advance(fx)
            self.assert_advanced(fx)

    def test_engine_lock_is_required(self):
        if sys.platform != "darwin":
            self.skipTest("the engine lock is taken only on macOS")
        fx = self.fixture()
        argv = ["recipe", "advance", "--checkout", str(fx.checkout), "--depot-tools", str(fx.depot_tools),
                "--from-revision", "HEAD"]
        with (fx.checkout / ".bark-engine.lock").open("a") as held, mock.patch("sys.argv", argv):
            fcntl.flock(held, fcntl.LOCK_EX)
            with self.assertRaisesRegex(ValueError, "engine lock"):
                build_engine.main()
        self.assert_untouched(fx)

    def test_resume_after_an_interruption_at_each_phase_boundary(self):
        for phase in ("restore", "checkout", "sync", "apply"):
            fx = self.fixture()
            with self.subTest(phase=phase), self.engine(fx):
                with mock.patch.object(build_engine, "record_advance", side_effect=self.stop_at(phase)):
                    with self.assertRaisesRegex(InterruptedError, phase):
                        self.advance(fx)
                state = json.loads((fx.checkout / ".bark-engine-advancing").read_text())
                self.assertEqual(state["phase"], phase)
                self.assertEqual(sorted(fx.outputs), sorted(p for p in (fx.src / "out").rglob("*") if p.is_file()))
                self.advance(fx)
                self.assert_advanced(fx)

    def test_resume_after_a_failure_inside_each_step(self):
        replace, copy, settle = Path.replace, shutil.copy2, build_engine.settle_times

        def stop_restore(staged, target):
            if target.name == "header.h":
                raise InterruptedError("restore")
            return replace(staged, target)

        def stop_mount(source, destination):
            if source.parent.name == "chromium_src":
                raise InterruptedError("apply")
            return copy(source, destination)

        failures = {
            "restore": (mock.patch.object(Path, "replace", stop_restore), InterruptedError, {}),
            "sync": (contextlib.nullcontext(), subprocess.CalledProcessError, {"FIXTURE_GCLIENT_FAIL": "runhooks"}),
            "apply": (mock.patch.object(build_engine.shutil, "copy2", stop_mount), InterruptedError, {}),
            "finish": (mock.patch.object(build_engine, "settle_times", side_effect=InterruptedError("finish")),
                       InterruptedError, {}),
        }
        for label, (failure, error, env) in failures.items():
            fx = self.fixture()
            with self.subTest(step=label), self.engine(fx):
                with failure, self.assertRaises(error):
                    self.advance(fx, **env)
                self.assertTrue((fx.checkout / ".bark-engine-advancing").exists())
                self.advance(fx)
                self.assert_advanced(fx)

    def test_fetch_failure_resumes(self):
        fx = self.fixture()
        with self.engine(fx):
            origin = git(fx.src, "remote", "get-url", "origin").strip()
            git(fx.src, "remote", "set-url", "origin", (fx.root / "missing").as_uri())
            with self.assertRaises(subprocess.CalledProcessError):
                self.advance(fx)
            self.assertEqual(git(fx.src, "rev-parse", "HEAD").strip(), fx.old_pin)
            self.assertFalse((fx.src / "bark").exists())
            git(fx.src, "remote", "set-url", "origin", origin)
            self.advance(fx)
            self.assert_advanced(fx)

    def test_a_half_advanced_checkout_refuses_other_commands(self):
        fx = self.fixture()
        with self.engine(fx):
            with mock.patch.object(build_engine, "record_advance", side_effect=self.stop_at("sync")):
                with self.assertRaises(InterruptedError):
                    self.advance(fx)
            with self.assertRaisesRegex(ValueError, "advance from bark-old"):
                self.advance(fx, revision="bark-other")
            common = ["--checkout", str(fx.checkout), "--depot-tools", str(fx.depot_tools)]
            for command in (["check"], ["build", "--dry-run"], ["prepare", "--resume", "--dry-run"],
                            ["update", "--from-revision", "bark-old", "--dry-run"]):
                with self.subTest(command=command[0]), mock.patch("sys.argv", ["recipe", *command, *common]):
                    with self.assertRaisesRegex(ValueError, "advance --from-revision bark-old"):
                        build_engine.main()
            self.advance(fx)
            self.assert_advanced(fx)

    def test_update_and_prepare_still_refuse_a_mismatched_pin(self):
        fx = self.fixture()
        with self.engine(fx):
            args = argparse.Namespace(resume=True, dry_run=False, jobs=2, from_revision="bark-old")
            for action in (build_engine.prepare, build_engine.update):
                with self.subTest(action=action.__name__):
                    with self.assertRaisesRegex(ValueError, f"HEAD is {fx.old_pin}, expected {fx.new_pin}"):
                        action(fx.checkout, fx.depot_tools, {}, args)
            self.assert_untouched(fx)

        @contextlib.contextmanager
        def snapshot_of(revision):
            yield revision, fx.old

        pins = json.loads((fx.new / "PINS.json").read_text())
        with mock.patch.multiple(update_checkout, HERE=fx.new, PINS=pins, recipe_snapshot=snapshot_of):
            with self.assertRaisesRegex(ValueError, "advance"):
                update_checkout.update_from_revision(fx.src, "bark-old", dry_run=False)
        self.assert_untouched(fx)


if __name__ == "__main__":
    unittest.main()
