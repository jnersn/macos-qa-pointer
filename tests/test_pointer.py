"""Tests for qa-pointer: static capability audit, Swift logic self-test, build-time allowlist, and read-only checks.

No test posts a real mouse event.
"""
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "qa-pointer.swift"
INSTALLER = ROOT / "install.sh"
SWIFTC = shutil.which("swiftc")


def compile_source(out_dir: str, *flags: str, extra_sources: list[Path] | None = None, name: str = "qa-pointer") -> Path:
    out = Path(out_dir) / name
    cmd = [swiftc_path(), "-O", "-swift-version", "5", "-module-cache-path", str(Path(out_dir) / "modules"), *flags, str(SOURCE)]
    if extra_sources:
        cmd += [str(p) for p in extra_sources]
    cmd += ["-o", str(out)]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        raise AssertionError(f"swiftc failed:\n{r.stderr[-3000:]}")
    return out


def swiftc_path() -> str:
    assert SWIFTC is not None
    return SWIFTC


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
            r"\.rightMouse(?!Down|Up)", r"\.otherMouse", r"CGEventTapCreate", r"QA_POINTER_",
        ]
        for pattern in forbidden:
            self.assertIsNone(re.search(pattern, code), pattern)


@unittest.skipUnless(SWIFTC, "swiftc not available")
class CompiledPointerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="qa-pointer-")
        cls.selftest = compile_source(cls.tmp.name, "-D", "SELFTEST", name="selftest")
        cls.unconfigured = compile_source(cls.tmp.name, name="unconfigured")
        cls.install_dir = Path(cls.tmp.name) / "bin"
        r = subprocess.run(
            [str(INSTALLER), "--allow", "com.example.one", "--allow", "com.example.two"],
            env={"PATH": "/usr/bin:/bin:/opt/homebrew/bin", "INSTALL_DIR": str(cls.install_dir)},
            capture_output=True, text=True, timeout=600,
        )
        if r.returncode != 0:
            raise AssertionError(f"install.sh failed:\n{r.stdout}\n{r.stderr}")
        cls.binary = cls.install_dir / "qa-pointer"

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_bin(self, binary: Path, *args: str):
        r = subprocess.run([str(binary), *args], capture_output=True, text=True, timeout=60)
        return r.returncode, (json.loads(r.stdout) if r.stdout.lstrip().startswith("{") else r.stdout)

    def test_logic_selftest_passes(self):
        r = subprocess.run([str(self.selftest), "selftest"], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"selftest: (\d+)/\1 checks passed")
        self.assertNotIn("FAIL", r.stdout)

    def test_unconfigured_binary_refuses_everything(self):
        code, out = self.run_bin(self.unconfigured, "status", "--bundle-id", "com.example.one")
        self.assertEqual((code, out["error"]["code"]), (2, "no_targets_configured"))

    def test_installer_requires_at_least_one_allow(self):
        r = subprocess.run([str(INSTALLER)], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 2)

    def test_shipped_binary_has_no_selftest(self):
        code, out = self.run_bin(self.binary, "selftest")
        self.assertEqual((code, out["error"]["code"]), (2, "unknown_command"))

    def test_version_help_and_compiled_allowlist(self):
        code, out = self.run_bin(self.binary, "version")
        self.assertEqual(code, 0)
        self.assertEqual(out["helper"], "qa-pointer")
        self.assertEqual(out["allowed_targets"], ["com.example.one", "com.example.two"])

        code, text = self.run_bin(self.binary, "help")
        self.assertEqual(code, 0)
        self.assertIn("--dry-run", text)

        # Multiple compiled targets -> --bundle-id is required and restricted to the compiled list
        code, out = self.run_bin(self.binary, "status")
        self.assertEqual((code, out["error"]["code"]), (2, "missing_value"))

        code, out = self.run_bin(self.binary, "status", "--bundle-id", "com.apple.finder")
        self.assertEqual((code, out["error"]["code"]), (2, "target_not_allowed"))

        code, out = self.run_bin(self.binary, "status", "--bundle-id", "com.example.one")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["target"]["bundle_id"], "com.example.one")
        for key in ("accessibility_trusted", "post_event_access", "input_ready"):
            self.assertIsInstance(out[key], bool)
        self.assertEqual(out["input_ready"], out["accessibility_trusted"] and out["post_event_access"])
        self.assertIsInstance(out["windows"], list)

    def test_bad_arguments_exit_2(self):
        for args in [
            [], ["frobnicate"], ["click", "--bundle-id", "com.example.one"],
            ["click", "--bundle-id", "com.example.one", "--window", "1", "--x", "nan", "--y", "2"],
            ["click", "--bundle-id", "com.example.one", "--window", "1", "--x", "1e3", "--y", "2"],
        ]:
            code, out = self.run_bin(self.binary, *args)
            self.assertEqual(code, 2, f"{args} -> {code} {out}")


if __name__ == "__main__":
    unittest.main()
