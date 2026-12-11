"""Tests for qa-pointer: static capability audit, Swift logic self-test, and read-only binary checks.

No test posts a real mouse event.
"""
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "qa-pointer.swift"
SWIFTC = shutil.which("swiftc")


def compile_source(out_dir: str, *flags: str) -> Path:
    out = Path(out_dir) / ("selftest" if "SELFTEST" in flags else "qa-pointer")
    cmd = [SWIFTC, "-O", "-swift-version", "5", "-module-cache-path", str(Path(out_dir) / "modules"), *flags, str(SOURCE), "-o", str(out)]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        raise AssertionError(f"swiftc failed:\n{r.stderr[-3000:]}")
    return out


class SourcePolicyTests(unittest.TestCase):
    """The source must not contain capabilities the helper promises not to have."""

    def test_no_forbidden_capabilities(self):
        text = SOURCE.read_text(encoding="utf-8")
        code = "\n".join(line.split("//")[0] for line in text.splitlines())
        forbidden = [
            r"CGEventCreateKeyboardEvent", r"keyboardEventSource", r"keyDown", r"\.keyUp", r"Process\(", r"NSTask", r"posix_spawn", r"\bsystem\(",
            r"\bexec[lv]p?\(", r"popen", r"AXIsProcessTrustedWithOptions", r"CGRequestPostEventAccess", r"kAXTrustedCheckOptionPrompt",
            r"\.activate\(", r"activate\(options", r"CGWindowListCreateImage", r"CGDisplayCreateImage", r"ScreenCaptureKit", r"screencapture",
            r"AXUIElement", r"NSAppleScript", r"osascript", r"URLSession", r"launchApplication", r"openApplication", r"tccutil", r"sqlite",
            r"\.rightMouse(?!Down|Up)", r"\.otherMouse", r"CGEventTapCreate",
        ]
        for pattern in forbidden:
            self.assertIsNone(re.search(pattern, code), pattern)


@unittest.skipUnless(SWIFTC, "swiftc not available")
class CompiledPointerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="qa-pointer-")
        cls.selftest = compile_source(cls.tmp.name, "-D", "SELFTEST")
        cls.binary = compile_source(cls.tmp.name)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_bin(self, *args: str, env_extra: dict[str, str] | None = None):
        env = {k: v for k, v in os.environ.items() if not k.startswith("QA_POINTER_")}
        if env_extra:
            env.update(env_extra)
        r = subprocess.run([str(self.binary), *args], capture_output=True, text=True, timeout=60, env=env)
        return r.returncode, (json.loads(r.stdout) if r.stdout.lstrip().startswith("{") else r.stdout)

    def test_logic_selftest_passes(self):
        r = subprocess.run([str(self.selftest), "selftest"], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"selftest: (\d+)/\1 checks passed")
        self.assertNotIn("FAIL", r.stdout)

    def test_shipped_binary_has_no_selftest(self):
        code, out = self.run_bin("selftest")
        self.assertEqual((code, out["error"]["code"]), (2, "unknown_command"))

    def test_version_help_and_status_are_read_only(self):
        code, out = self.run_bin("version")
        self.assertEqual((code, out["helper"]), (0, "qa-pointer"))
        code, text = self.run_bin("help")
        self.assertEqual(code, 0)
        self.assertIn("--dry-run", text)
        code, out = self.run_bin("status", "--bundle-id", "com.example.notrunning")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["target"]["bundle_id"], "com.example.notrunning")
        for key in ("accessibility_trusted", "post_event_access", "input_ready"):
            self.assertIsInstance(out[key], bool)
        self.assertEqual(out["input_ready"], out["accessibility_trusted"] and out["post_event_access"])
        self.assertIsInstance(out["windows"], list)

    def test_bundle_id_policy_and_allowlist(self):
        code, out = self.run_bin("status")
        self.assertEqual((code, out["error"]["code"]), (2, "missing_value"))
        code, out = self.run_bin("status", env_extra={"QA_POINTER_ALLOWED_BUNDLE_IDS": "com.example.one"})
        self.assertEqual(code, 0, out)
        self.assertEqual(out["target"]["bundle_id"], "com.example.one")
        code, out = self.run_bin("status", "--bundle-id", "com.example.other", env_extra={"QA_POINTER_ALLOWED_BUNDLE_IDS": "com.example.one"})
        self.assertEqual((code, out["error"]["code"]), (2, "target_not_allowed"))
        code, out = self.run_bin("status", "--bundle-id", "bad id with spaces")
        self.assertEqual((code, out["error"]["code"]), (2, "bad_bundle_id"))

    def test_bad_arguments_exit_2(self):
        for args in [
            [], ["frobnicate"], ["click", "--bundle-id", "com.example.app"],
            ["click", "--bundle-id", "com.example.app", "--window", "1", "--x", "nan", "--y", "2"],
            ["click", "--bundle-id", "com.example.app", "--window", "1", "--x", "1e3", "--y", "2"],
        ]:
            code, out = self.run_bin(*args)
            self.assertEqual(code, 2, f"{args} -> {code} {out}")


if __name__ == "__main__":
    unittest.main()
