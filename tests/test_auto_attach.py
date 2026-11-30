"""Auto-attach: the sourced shell snippet and the installer block around it.

The shell cases run a real interactive Bash (and zsh when it is installed) on a
private pseudo-terminal with a recording stand-in for tmux first on PATH, so
they never reach a developer's own tmux server.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import pty
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


REPO_ROOT = Path(__file__).resolve().parents[1]
AUTO_ATTACH_SCRIPT = REPO_ROOT / "scripts/auto-attach.sh"
MODULE_PATH = REPO_ROOT / "scripts/manage-user-config.py"
SPEC = importlib.util.spec_from_file_location("manage_user_config", MODULE_PATH)
assert SPEC and SPEC.loader
manage = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = manage
SPEC.loader.exec_module(manage)

BEGIN = "# >>> muxpager auto-attach >>>"
END = "# <<< muxpager auto-attach <<<"
# Documentation-only addresses (RFC 5737).
SSH_CONNECTION = "192.0.2.10 50000 192.0.2.20 22"

FAKE_TMUX = """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_TMUX_LOG"
case "$1" in
    has-session) exit "${FAKE_HAS_SESSION_STATUS:-0}" ;;
    *) exit "${FAKE_TMUX_STATUS:-0}" ;;
esac
"""

# Sourcing must leave the shell running, succeed, and leave no helper behind.
PROBE = (
    '. "$AUTO_ATTACH_UNDER_TEST"; '
    "printf 'status=%s\\n' \"$?\" > \"$PROBE_RESULT\"; "
    "if command -v __muxpager_auto_attach >/dev/null 2>&1; then "
    "echo leaked >> \"$PROBE_RESULT\"; fi"
)


def run_on_terminal(argv: list[str], env: dict[str, str], terminal: bool) -> str:
    """Run argv with a pseudo-terminal (or nothing) attached; return its output."""
    if not terminal:
        completed = subprocess.run(
            argv,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
            check=False,
        )
        return completed.stdout.decode("utf-8", "replace")
    master, slave = pty.openpty()
    try:
        # A new session keeps the interactive shell away from the terminal the
        # test suite itself was started from.
        subprocess.run(
            argv,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            timeout=60,
            check=False,
            start_new_session=True,
        )
        # The shell has exited, so everything it printed is already buffered.
        os.set_blocking(master, False)
        chunks = []
        while True:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks).decode("utf-8", "replace")
    finally:
        os.close(slave)
        os.close(master)


class ShellHarness(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        self.fake_bin = self.root / "bin"
        self.fake_bin.mkdir()
        fake_tmux = self.fake_bin / "tmux"
        fake_tmux.write_text(FAKE_TMUX, encoding="utf-8")
        fake_tmux.chmod(0o755)
        self.tmux_log = self.root / "tmux.log"
        self.probe_result = self.root / "probe.txt"

    def environment(self, **overrides: str | None) -> dict[str, str]:
        # Built from scratch: the suite may itself run inside tmux, over SSH,
        # or in an editor terminal, and none of that may leak into a case.
        env: dict[str, str | None] = {
            "HOME": str(self.home),
            "PATH": f"{self.fake_bin}:/usr/bin:/bin",
            "TERM": "xterm-256color",
            "SSH_CONNECTION": SSH_CONNECTION,
            "FAKE_TMUX_LOG": str(self.tmux_log),
            "PROBE_RESULT": str(self.probe_result),
            "AUTO_ATTACH_UNDER_TEST": str(AUTO_ATTACH_SCRIPT),
            # Even a real tmux could only reach an empty private socket.
            "TMUX_TMPDIR": str(self.root),
        }
        env.update(overrides)
        return {key: value for key, value in env.items() if value is not None}

    def tmux_calls(self) -> list[str]:
        if not self.tmux_log.exists():
            return []
        return self.tmux_log.read_text(encoding="utf-8").splitlines()


class AutoAttachScriptCases:
    """Behaviour of scripts/auto-attach.sh, shared by every supported shell."""

    shell = ""
    interactive: list[str] = []
    non_interactive: list[str] = []

    def source_script(
        self,
        *,
        terminal: bool = True,
        interactive: bool = True,
        **overrides: str | None,
    ) -> list[str]:
        flags = self.interactive if interactive else self.non_interactive
        self.terminal_output = run_on_terminal(
            [self.shell, *flags, "-c", PROBE],
            self.environment(**overrides),
            terminal,
        )
        self.assertEqual(
            "status=0\n",
            self.probe_result.read_text(encoding="utf-8"),
            "sourcing must succeed, keep the shell alive and leave no helper",
        )
        return self.tmux_calls()

    def test_attaches_to_an_existing_session(self) -> None:
        self.assertEqual(["has-session", "attach-session"], self.source_script())

    def test_starts_a_session_when_none_exists(self) -> None:
        self.assertEqual(
            ["has-session", "new-session"],
            self.source_script(FAKE_HAS_SESSION_STATUS="1"),
        )

    def test_plain_ssh_terminal_without_ssh_connection_still_attaches(self) -> None:
        self.assertEqual(
            ["has-session", "attach-session"],
            self.source_script(SSH_CONNECTION=None, SSH_TTY="/dev/pts/7"),
        )

    def test_editor_terminal_over_remote_ssh_attaches(self) -> None:
        self.assertEqual(
            ["has-session", "attach-session"],
            self.source_script(TERM_PROGRAM="vscode"),
        )

    def test_a_failing_tmux_leaves_an_ordinary_shell(self) -> None:
        self.assertEqual(
            ["has-session", "attach-session"],
            self.source_script(FAKE_TMUX_STATUS="1"),
        )

    def test_does_nothing_inside_tmux(self) -> None:
        self.assertEqual([], self.source_script(TMUX="/tmp/tmux-0/default,1,0"))

    def test_does_nothing_on_a_local_terminal(self) -> None:
        self.assertEqual([], self.source_script(SSH_CONNECTION=None))

    def test_does_nothing_when_opted_out(self) -> None:
        self.assertEqual([], self.source_script(MUXPAGER_NO_AUTO_ATTACH="1"))

    def test_does_nothing_for_an_editor_agent_shell(self) -> None:
        self.assertEqual([], self.source_script(CURSOR_AGENT="1"))

    def test_does_nothing_for_an_editor_environment_probe(self) -> None:
        self.assertEqual(
            [], self.source_script(VSCODE_RESOLVING_ENVIRONMENT="1")
        )

    def test_does_nothing_without_a_terminal(self) -> None:
        self.assertEqual([], self.source_script(terminal=False))

    def test_does_nothing_in_a_non_interactive_shell(self) -> None:
        self.assertEqual([], self.source_script(interactive=False))

    def test_stays_silent_when_tmux_is_not_installed(self) -> None:
        self.assertEqual([], self.source_script(PATH=str(self.root / "empty")))
        self.assertNotIn("not found", self.terminal_output)


class BashAutoAttachTests(AutoAttachScriptCases, ShellHarness):
    shell = shutil.which("bash") or "/bin/bash"
    interactive = ["--norc", "--noprofile", "-i"]
    non_interactive = ["--norc", "--noprofile"]


@unittest.skipUnless(shutil.which("zsh"), "zsh is not installed")
class ZshAutoAttachTests(AutoAttachScriptCases, ShellHarness):
    shell = shutil.which("zsh") or "zsh"
    interactive = ["-f", "-i"]
    non_interactive = ["-f"]


class InstallerAutoAttachTests(ShellHarness):
    def setUp(self) -> None:
        super().setUp()
        self.bashrc = self.home / ".bashrc"
        self.zshrc = self.home / ".zshrc"

    def install(
        self, choice: str = "keep", shell: str = "/bin/bash", **extra: str
    ) -> str:
        environ = {
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "SHELL": shell,
            **extra,
        }
        output = io.StringIO()
        with mock.patch.dict(os.environ, environ), contextlib.redirect_stdout(output):
            if "ZDOTDIR" not in extra:
                os.environ.pop("ZDOTDIR", None)
            manage.install(REPO_ROOT, choice)
        return output.getvalue()

    def uninstall(self) -> None:
        environ = {
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / ".config"),
        }
        with mock.patch.dict(os.environ, environ):
            manage.uninstall()

    def record(self) -> dict:
        state = self.home / ".config/muxpager/install.json"
        return json.loads(state.read_text(encoding="utf-8"))["auto_attach"]

    def test_plain_install_leaves_startup_files_alone(self) -> None:
        self.bashrc.write_text("export EXISTING=1\n", encoding="utf-8")
        before = self.bashrc.stat().st_mtime_ns

        self.assertEqual("", self.install())

        self.assertEqual("export EXISTING=1\n", self.bashrc.read_text(encoding="utf-8"))
        self.assertEqual(before, self.bashrc.stat().st_mtime_ns)
        self.assertFalse(self.zshrc.exists())
        self.assertEqual({"enabled": False}, self.record())

    def test_enable_adds_exactly_one_block_and_keeps_content_and_mode(self) -> None:
        self.bashrc.write_text("export EXISTING=1\n", encoding="utf-8")
        self.bashrc.chmod(0o640)

        first = self.install("enable")
        self.install("enable")

        content = self.bashrc.read_text(encoding="utf-8")
        script = shlex.quote(str(REPO_ROOT / "scripts/auto-attach.sh"))
        self.assertEqual(
            "export EXISTING=1\n\n"
            f"{BEGIN}\n"
            f"if [ -r {script} ]; then . {script}; fi\n"
            f"{END}\n",
            content,
        )
        self.assertEqual(0o640, self.bashrc.stat().st_mode & 0o777)
        self.assertIn(f"Auto-attach: enabled in {self.bashrc}", first)
        self.assertEqual(
            {
                "enabled": True,
                "entry_path": str(self.bashrc),
                "write_path": str(self.bashrc),
                "original_kind": "regular",
            },
            self.record(),
        )

    def test_choice_survives_a_plain_reinstall_from_another_shell(self) -> None:
        self.install("enable")
        enabled = self.bashrc.read_text(encoding="utf-8")

        # `./install.sh` rerun with no option, from a shell that is not Bash.
        self.install("keep", shell="/usr/bin/fish")

        self.assertEqual(enabled, self.bashrc.read_text(encoding="utf-8"))
        self.assertTrue(self.record()["enabled"])

    def test_disable_restores_the_original_file(self) -> None:
        original = "# my settings\nexport EXISTING=1\nalias ll='ls -l'\n"
        self.bashrc.write_text(original, encoding="utf-8")

        self.install("enable")
        output = self.install("disable")

        self.assertEqual(original, self.bashrc.read_text(encoding="utf-8"))
        self.assertIn("Auto-attach: disabled", output)
        self.assertEqual({"enabled": False}, self.record())
        self.install("keep")
        self.assertEqual(original, self.bashrc.read_text(encoding="utf-8"))

    def test_disable_clears_a_block_no_install_record_knows_about(self) -> None:
        self.bashrc.write_text(
            f"export EXISTING=1\n\n{BEGIN}\ntmux attach\n{END}\n", encoding="utf-8"
        )

        self.install("disable")

        self.assertEqual("export EXISTING=1\n", self.bashrc.read_text(encoding="utf-8"))

    def test_uninstall_restores_an_existing_file(self) -> None:
        self.bashrc.write_text("export EXISTING=1\n", encoding="utf-8")

        self.install("enable")
        self.uninstall()

        self.assertEqual("export EXISTING=1\n", self.bashrc.read_text(encoding="utf-8"))

    def test_uninstall_deletes_a_startup_file_the_installer_created(self) -> None:
        self.install("enable")
        self.install("keep")
        self.assertEqual("missing", self.record()["original_kind"])

        self.uninstall()

        self.assertFalse(self.bashrc.exists())

    def test_zsh_login_shell_uses_zshrc(self) -> None:
        self.bashrc.write_text("export EXISTING=1\n", encoding="utf-8")

        self.install("enable", shell="/usr/bin/zsh")

        self.assertIn(BEGIN, self.zshrc.read_text(encoding="utf-8"))
        self.assertEqual("export EXISTING=1\n", self.bashrc.read_text(encoding="utf-8"))

    def test_zsh_honours_zdotdir(self) -> None:
        zdotdir = self.root / "zsh config"
        zdotdir.mkdir()

        self.install("enable", shell="/usr/bin/zsh", ZDOTDIR=str(zdotdir))

        self.assertIn(BEGIN, (zdotdir / ".zshrc").read_text(encoding="utf-8"))
        self.assertFalse(self.zshrc.exists())

    def test_changing_login_shell_moves_the_block(self) -> None:
        self.bashrc.write_text("export EXISTING=1\n", encoding="utf-8")
        self.install("enable")

        self.install("enable", shell="/usr/bin/zsh")

        self.assertEqual("export EXISTING=1\n", self.bashrc.read_text(encoding="utf-8"))
        self.assertIn(BEGIN, self.zshrc.read_text(encoding="utf-8"))
        self.assertEqual(str(self.zshrc), self.record()["entry_path"])
        self.uninstall()
        self.assertFalse(self.zshrc.exists())

    def test_unsupported_login_shell_fails_before_changing_anything(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "bash and zsh.*found fish"):
            self.install("enable", shell="/usr/bin/fish")

        self.assertEqual([], sorted(path.name for path in self.home.iterdir()))

    def test_symlinked_startup_file_is_edited_through_the_link(self) -> None:
        dotfiles = self.root / "dotfiles"
        dotfiles.mkdir()
        target = dotfiles / "bashrc"
        target.write_text("export EXISTING=1\n", encoding="utf-8")
        self.bashrc.symlink_to(target)

        self.install("enable")

        self.assertTrue(self.bashrc.is_symlink())
        self.assertIn(BEGIN, target.read_text(encoding="utf-8"))
        self.assertEqual("external-symlink", self.record()["original_kind"])

        self.install("disable")

        self.assertTrue(self.bashrc.is_symlink())
        self.assertEqual("export EXISTING=1\n", target.read_text(encoding="utf-8"))

    def test_incomplete_block_is_reported_instead_of_guessed(self) -> None:
        self.bashrc.write_text(f"export EXISTING=1\n{BEGIN}\n", encoding="utf-8")

        with self.assertRaisesRegex(RuntimeError, "incomplete"):
            self.install("enable")

        self.assertEqual(
            f"export EXISTING=1\n{BEGIN}\n", self.bashrc.read_text(encoding="utf-8")
        )
        self.assertEqual([".bashrc"], [path.name for path in self.home.iterdir()])

    def relocated_project(self) -> Path:
        project = self.root / "it's a project"
        (project / "scripts").mkdir(parents=True)
        shutil.copy(AUTO_ATTACH_SCRIPT, project / "scripts/auto-attach.sh")
        return project

    def test_installed_block_opens_tmux_in_a_new_bash_terminal(self) -> None:
        # The checkout path needs shell quoting, and the block must still work.
        manage.install_auto_attach(self.relocated_project(), self.bashrc)

        run_on_terminal(
            [shutil.which("bash") or "/bin/bash", "--noprofile", "-i", "-c", "true"],
            self.environment(),
            terminal=True,
        )

        self.assertEqual(["has-session", "attach-session"], self.tmux_calls())

    @unittest.skipUnless(shutil.which("zsh"), "zsh is not installed")
    def test_installed_block_opens_tmux_in_a_new_zsh_terminal(self) -> None:
        manage.install_auto_attach(self.relocated_project(), self.zshrc)

        run_on_terminal(
            [shutil.which("zsh") or "zsh", "-i", "-c", "true"],
            self.environment(ZDOTDIR=str(self.home)),
            terminal=True,
        )

        self.assertEqual(["has-session", "attach-session"], self.tmux_calls())

    def test_block_for_a_removed_checkout_is_harmless(self) -> None:
        manage.install_auto_attach(self.root / "deleted checkout", self.bashrc)
        marker = self.root / "status.txt"

        run_on_terminal(
            [
                shutil.which("bash") or "/bin/bash",
                "--noprofile",
                "-i",
                "-c",
                f"printf '%s' \"$?\" > '{marker}'",
            ],
            self.environment(),
            terminal=True,
        )

        self.assertEqual([], self.tmux_calls())
        self.assertEqual("0", marker.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
