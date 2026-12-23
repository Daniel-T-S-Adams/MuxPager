#!/usr/bin/env python3
"""Install or remove this project's managed tmux and agent configuration."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import tempfile
from typing import Any


PROJECT_NAME = "muxpager"
LEGACY_PROJECT_NAME = "tmux-agent-console"
TMUX_BEGIN = "# >>> muxpager managed configuration >>>"
TMUX_END = "# <<< muxpager managed configuration <<<"
LEGACY_TMUX_BEGIN = "# >>> tmux-agent-console managed configuration >>>"
LEGACY_TMUX_END = "# <<< tmux-agent-console managed configuration <<<"
AUTO_ATTACH_BEGIN = "# >>> muxpager auto-attach >>>"
AUTO_ATTACH_END = "# <<< muxpager auto-attach <<<"
AUTO_ATTACH_SCRIPT = Path("scripts") / "auto-attach.sh"
AUTO_ATTACH_SHELLS = ("bash", "zsh")
MANAGED_HOOK_MARKERS = (
    "/.local/libexec/muxpager/hooks/",
    "/.local/libexec/tmux-agent-console/hooks/",
    "/plugins/tmux-agent-status/hooks/",
)
MANAGED_CLAUDE_PERMISSIONS = ("mcp__muxpager__ask_choice",)
# Hooks that exist only for Telegram: they route a single-choice question to
# the ask_choice tool, whose buttons appear only in Telegram.
TELEGRAM_ONLY_HOOK_MARKERS = ("/hooks/choice-redirect.sh",)


def home_dir() -> Path:
    return Path(os.environ.get("HOME", str(Path.home()))).expanduser().resolve()


def config_home() -> Path:
    return Path(
        os.environ.get("XDG_CONFIG_HOME", str(home_dir() / ".config"))
    ).expanduser()


def state_path() -> Path:
    return config_home() / PROJECT_NAME / "install.json"


def legacy_state_path() -> Path:
    return config_home() / LEGACY_PROJECT_NAME / "install.json"


def atomic_write(path: Path, content: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary_name = tempfile.mkstemp(
        dir=path.parent, prefix=f".{path.name}.", text=True
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise


def json_load(path: Path, default: dict[str, Any] | None = None) -> dict[str, Any]:
    if not path.exists():
        return dict(default or {})
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"{path} is not valid JSON: {exc}") from exc
    if not isinstance(payload, dict):
        raise RuntimeError(f"{path} must contain a JSON object")
    return payload


def json_write(path: Path, payload: dict[str, Any], mode: int = 0o600) -> None:
    atomic_write(path, json.dumps(payload, indent=2) + "\n", mode)


def tmux_quote(value: str) -> str:
    if "\n" in value or "\r" in value:
        raise RuntimeError("The project path cannot contain a newline")
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$")
    return f'"{escaped}"'


def strip_managed_block(content: str, begin: str, end: str, label: str) -> str:
    while begin in content:
        before, remainder = content.split(begin, 1)
        if end not in remainder:
            raise RuntimeError(f"The managed block in {label} is incomplete")
        _, after = remainder.split(end, 1)
        content = before.rstrip() + "\n" + after.lstrip("\n")
    return content


def strip_tmux_block(content: str) -> str:
    for begin, end in (
        (TMUX_BEGIN, TMUX_END),
        (LEGACY_TMUX_BEGIN, LEGACY_TMUX_END),
    ):
        content = strip_managed_block(content, begin, end, "~/.tmux.conf")
    return content.rstrip()


def resolve_write_path(path: Path, own_target: Path) -> tuple[Path, str]:
    if path.is_symlink():
        resolved = path.resolve()
        if resolved == own_target.resolve():
            path.unlink()
            return path, "legacy-project-symlink"
        if not resolved.exists():
            raise RuntimeError(f"Refusing to modify broken symlink: {path}")
        return resolved, "external-symlink"
    return path, "regular" if path.exists() else "missing"


def install_tmux(project_root: Path) -> dict[str, str]:
    entry_path = home_dir() / ".tmux.conf"
    write_path, original_kind = resolve_write_path(
        entry_path, project_root / ".tmux.conf"
    )
    existing = write_path.read_text(encoding="utf-8") if write_path.exists() else ""
    existing = strip_tmux_block(existing)
    block = (
        f"{TMUX_BEGIN}\n"
        f"source-file {tmux_quote(str(project_root / '.tmux.conf'))}\n"
        f"{TMUX_END}"
    )
    combined = f"{existing}\n\n{block}\n" if existing else f"{block}\n"
    atomic_write(write_path, combined)
    return {
        "entry_path": str(entry_path),
        "write_path": str(write_path),
        "original_kind": original_kind,
    }


def login_shell_name() -> str:
    shell = os.environ.get("SHELL", "")
    if not shell:
        try:
            shell = pwd.getpwuid(os.getuid()).pw_shell
        except KeyError:
            shell = ""
    return Path(shell).name


def shell_startup_file() -> Path:
    """Return the interactive startup file of the user's login shell."""
    shell = login_shell_name()
    if shell == "bash":
        return home_dir() / ".bashrc"
    if shell == "zsh":
        zdotdir = os.environ.get("ZDOTDIR", "")
        return (Path(zdotdir).expanduser() if zdotdir else home_dir()) / ".zshrc"
    raise RuntimeError(
        "Auto-attach supports "
        + " and ".join(AUTO_ATTACH_SHELLS)
        + f" login shells (found {shell or 'none'}). Source "
        f"{AUTO_ATTACH_SCRIPT} from your shell's interactive startup file instead."
    )


def resolve_startup_file(entry_path: Path) -> tuple[Path, str]:
    """Follow a dotfile-manager symlink so the link itself is never replaced."""
    if entry_path.is_symlink():
        resolved = entry_path.resolve()
        if not resolved.exists():
            raise RuntimeError(f"Refusing to modify broken symlink: {entry_path}")
        return resolved, "external-symlink"
    return entry_path, "regular" if entry_path.exists() else "missing"


def strip_auto_attach_block(content: str, label: str) -> str:
    stripped = strip_managed_block(content, AUTO_ATTACH_BEGIN, AUTO_ATTACH_END, label)
    if stripped != content:
        # Removing a block at the very top leaves the joining newline behind.
        stripped = stripped.lstrip("\n")
    return stripped.rstrip("\n")


def existing_mode(path: Path, default: int) -> int:
    try:
        return path.stat().st_mode & 0o777
    except OSError:
        return default


def check_auto_attach_target(entry_path: Path) -> None:
    """Raise for a startup file the installer would refuse to edit."""
    write_path, _ = resolve_startup_file(entry_path)
    if write_path.exists():
        strip_auto_attach_block(
            write_path.read_text(encoding="utf-8"), str(entry_path)
        )


def install_auto_attach(project_root: Path, entry_path: Path) -> dict[str, Any]:
    script = str(project_root / AUTO_ATTACH_SCRIPT)
    if "\n" in script or "\r" in script:
        raise RuntimeError("The project path cannot contain a newline")
    write_path, original_kind = resolve_startup_file(entry_path)
    existing = write_path.read_text(encoding="utf-8") if write_path.exists() else ""
    existing = strip_auto_attach_block(existing, str(entry_path))
    quoted = shlex.quote(script)
    # An `if` rather than `[ -r ... ] && .` so a missing checkout does not leave
    # a failing exit status behind as the last command of the startup file.
    block = (
        f"{AUTO_ATTACH_BEGIN}\n"
        f"if [ -r {quoted} ]; then . {quoted}; fi\n"
        f"{AUTO_ATTACH_END}"
    )
    combined = f"{existing}\n\n{block}\n" if existing else f"{block}\n"
    # Shell startup files are normally world-readable; keep the mode they had.
    atomic_write(write_path, combined, existing_mode(write_path, 0o644))
    return {
        "enabled": True,
        "entry_path": str(entry_path),
        "write_path": str(write_path),
        "original_kind": original_kind,
    }


def remove_auto_attach(write_path: Path, original_kind: str) -> None:
    if not write_path.exists():
        return
    original = write_path.read_text(encoding="utf-8")
    if AUTO_ATTACH_BEGIN not in original:
        return
    content = strip_auto_attach_block(original, str(write_path))
    if content:
        atomic_write(write_path, content + "\n", existing_mode(write_path, 0o644))
    elif original_kind == "missing":
        write_path.unlink(missing_ok=True)
    else:
        atomic_write(write_path, "", existing_mode(write_path, 0o644))


def remove_recorded_auto_attach(record: dict[str, Any]) -> None:
    write_path = str(record.get("write_path") or "")
    if write_path:
        remove_auto_attach(Path(write_path), str(record.get("original_kind", "")))


def configure_auto_attach(
    project_root: Path, previous: dict[str, Any], choice: str
) -> dict[str, Any]:
    """Apply --auto-attach enable|disable|keep and return the new record."""
    old = previous.get("auto_attach")
    old = dict(old) if isinstance(old, dict) else {}
    was_enabled = bool(old.get("enabled")) and bool(old.get("entry_path"))

    if choice == "disable" or (choice == "keep" and not was_enabled):
        remove_recorded_auto_attach(old)
        if choice == "disable":
            # Also clear a block that no install record knows about, such as
            # one left behind after the record itself was deleted. The file
            # existed before this run, so it is emptied rather than deleted.
            try:
                write_path, _ = resolve_startup_file(shell_startup_file())
            except RuntimeError:
                write_path = None
            if write_path is not None:
                remove_auto_attach(write_path, "regular")
            print("Auto-attach: disabled")
        return {"enabled": False}

    if choice == "keep":
        # A plain reinstall refreshes the block where it already lives instead
        # of re-deriving the file from whichever shell runs the installer.
        entry_path = Path(str(old["entry_path"]))
    else:
        entry_path = shell_startup_file()
    record = install_auto_attach(project_root, entry_path)
    if was_enabled and old.get("write_path") == record["write_path"]:
        if isinstance(old.get("original_kind"), str):
            record["original_kind"] = old["original_kind"]
    else:
        # The login shell changed since the last install.
        remove_recorded_auto_attach(old)
    print(f"Auto-attach: enabled in {record['entry_path']}")
    return record


def hook_is_managed(hook: Any) -> bool:
    if not isinstance(hook, dict):
        return False
    command = str(hook.get("command", ""))
    return any(marker in command for marker in MANAGED_HOOK_MARKERS)


def remove_managed_hooks(payload: dict[str, Any]) -> dict[str, Any]:
    hooks = payload.get("hooks")
    cleaned_events: dict[str, Any] = {}
    if isinstance(hooks, dict):
        for event, entries in hooks.items():
            if not isinstance(entries, list):
                cleaned_events[event] = entries
                continue
            cleaned_entries: list[Any] = []
            for entry in entries:
                if not isinstance(entry, dict) or not isinstance(
                    entry.get("hooks"), list
                ):
                    cleaned_entries.append(entry)
                    continue
                cleaned_entry = dict(entry)
                cleaned_entry["hooks"] = [
                    hook for hook in entry["hooks"] if not hook_is_managed(hook)
                ]
                if cleaned_entry["hooks"]:
                    cleaned_entries.append(cleaned_entry)
            if cleaned_entries:
                cleaned_events[event] = cleaned_entries
        if cleaned_events:
            payload["hooks"] = cleaned_events
        else:
            payload.pop("hooks", None)

    permissions = payload.get("permissions")
    if isinstance(permissions, dict):
        allow = permissions.get("allow")
        if isinstance(allow, list):
            permissions["allow"] = [
                rule for rule in allow if rule not in MANAGED_CLAUDE_PERMISSIONS
            ]
            if not permissions["allow"]:
                permissions.pop("allow", None)
        if not permissions:
            payload.pop("permissions", None)
    return payload


def merge_hook_template(
    existing: dict[str, Any], template: dict[str, Any]
) -> dict[str, Any]:
    existing = remove_managed_hooks(existing)
    target_hooks = existing.setdefault("hooks", {})
    if not isinstance(target_hooks, dict):
        raise RuntimeError("The existing 'hooks' value must be a JSON object")
    source_hooks = template.get("hooks")
    if not isinstance(source_hooks, dict):
        raise RuntimeError("The project hook template has no hooks object")
    for event, entries in source_hooks.items():
        if not isinstance(entries, list):
            raise RuntimeError(f"The project hook event {event} must be a list")
        current = target_hooks.setdefault(event, [])
        if not isinstance(current, list):
            raise RuntimeError(f"The existing hook event {event} must be a list")
        current.extend(entries)

    source_permissions = template.get("permissions")
    if isinstance(source_permissions, dict):
        source_allow = source_permissions.get("allow")
        if not isinstance(source_allow, list):
            raise RuntimeError("The project permission allowlist must be a list")
        target_permissions = existing.setdefault("permissions", {})
        if not isinstance(target_permissions, dict):
            raise RuntimeError("The existing 'permissions' value must be a JSON object")
        target_allow = target_permissions.setdefault("allow", [])
        if not isinstance(target_allow, list):
            raise RuntimeError("The existing permission allowlist must be a list")
        for rule in source_allow:
            if rule not in target_allow:
                target_allow.append(rule)
    return existing


def without_telegram(template: dict[str, Any]) -> dict[str, Any]:
    """Return the hook template without its Telegram-only hooks and permissions."""
    template = json.loads(json.dumps(template))
    hooks = template.get("hooks")
    if isinstance(hooks, dict):
        for event in list(hooks):
            entries = hooks[event]
            if not isinstance(entries, list):
                continue
            kept: list[Any] = []
            for entry in entries:
                if isinstance(entry, dict) and isinstance(entry.get("hooks"), list):
                    entry = dict(entry)
                    entry["hooks"] = [
                        hook
                        for hook in entry["hooks"]
                        if not (
                            isinstance(hook, dict)
                            and any(
                                marker in str(hook.get("command", ""))
                                for marker in TELEGRAM_ONLY_HOOK_MARKERS
                            )
                        )
                    ]
                    if not entry["hooks"]:
                        continue
                kept.append(entry)
            if kept:
                hooks[event] = kept
            else:
                del hooks[event]
    permissions = template.get("permissions")
    if isinstance(permissions, dict) and isinstance(permissions.get("allow"), list):
        permissions["allow"] = [
            rule
            for rule in permissions["allow"]
            if rule not in MANAGED_CLAUDE_PERMISSIONS
        ]
        if not permissions["allow"]:
            permissions.pop("allow")
        if not permissions:
            template.pop("permissions")
    return template


def resolve_telegram(previous: dict[str, Any], choice: str) -> bool:
    if choice == "enable":
        return True
    if choice == "disable":
        return False
    # 'keep': the choice made by an earlier install; Telegram is on by default.
    return previous.get("telegram") is not False


def install_hook_config(
    destination: Path,
    template_path: Path,
    project_root: Path,
    telegram: bool = True,
) -> dict[str, str]:
    write_path, original_kind = resolve_write_path(destination, template_path)
    existing = json_load(write_path)
    template = json_load(template_path)
    if not telegram:
        template = without_telegram(template)
    merged = merge_hook_template(existing, template)
    json_write(write_path, merged)
    return {
        "entry_path": str(destination),
        "write_path": str(write_path),
        "original_kind": original_kind,
    }


def install(
    project_root: Path, auto_attach: str = "keep", telegram: str = "keep"
) -> None:
    project_root = project_root.resolve()
    previous = json_load(state_path())
    if not previous:
        previous = json_load(legacy_state_path())
    telegram_on = resolve_telegram(previous, telegram)
    if auto_attach == "enable":
        # Fail before touching anything when the login shell is unsupported
        # or its startup file cannot be edited safely.
        check_auto_attach_target(shell_startup_file())
    metadata: dict[str, Any] = {
        "project_root": str(project_root),
        "tmux": install_tmux(project_root),
        "codex": install_hook_config(
            home_dir() / ".codex" / "hooks.json",
            project_root / "config" / "codex-hooks.json",
            project_root,
            telegram_on,
        ),
        "claude": install_hook_config(
            home_dir() / ".claude" / "settings.json",
            project_root / "config" / "claude-hooks.json",
            project_root,
            telegram_on,
        ),
        "telegram": telegram_on,
    }
    if previous.get("project_root") == str(project_root):
        for section in ("tmux", "codex", "claude"):
            old_section = previous.get(section)
            new_section = metadata[section]
            if (
                isinstance(old_section, dict)
                and old_section.get("write_path") == new_section.get("write_path")
                and isinstance(old_section.get("original_kind"), str)
            ):
                new_section["original_kind"] = old_section["original_kind"]
    metadata["auto_attach"] = configure_auto_attach(
        project_root, previous, auto_attach
    )
    json_write(state_path(), metadata)
    legacy_state_path().unlink(missing_ok=True)


def telegram_status() -> str:
    """Return "on" or "off" for the recorded install; "on" when none is recorded."""
    return "off" if json_load(state_path()).get("telegram") is False else "on"


def remove_tmux(metadata: dict[str, Any]) -> None:
    write_path = Path(str(metadata.get("write_path", home_dir() / ".tmux.conf")))
    if not write_path.exists():
        return
    content = strip_tmux_block(write_path.read_text(encoding="utf-8"))
    if content:
        atomic_write(write_path, content + "\n")
    elif metadata.get("original_kind") in {"missing", "legacy-project-symlink"}:
        write_path.unlink(missing_ok=True)
    else:
        atomic_write(write_path, "")


def remove_hook_config(metadata: dict[str, Any]) -> None:
    write_path = Path(str(metadata.get("write_path", "")))
    if not write_path.exists():
        return
    cleaned = remove_managed_hooks(json_load(write_path))
    if not cleaned and metadata.get("original_kind") in {
        "missing",
        "legacy-project-symlink",
    }:
        write_path.unlink(missing_ok=True)
    else:
        json_write(write_path, cleaned)


def uninstall() -> None:
    install_record = state_path()
    metadata = json_load(install_record)
    if not metadata:
        install_record = legacy_state_path()
        metadata = json_load(install_record)
    if not metadata:
        raise RuntimeError("No managed installation record was found")
    remove_tmux(dict(metadata.get("tmux") or {}))
    remove_hook_config(dict(metadata.get("codex") or {}))
    remove_hook_config(dict(metadata.get("claude") or {}))
    auto_attach = metadata.get("auto_attach")
    if isinstance(auto_attach, dict):
        remove_recorded_auto_attach(auto_attach)
    install_record.unlink(missing_ok=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "uninstall", "telegram-status"))
    parser.add_argument(
        "--project-root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
    )
    parser.add_argument(
        "--auto-attach",
        choices=("enable", "disable", "keep"),
        default="keep",
        help=(
            "Open tmux automatically in new SSH terminals. 'keep' (the default) "
            "preserves the choice made by an earlier install."
        ),
    )
    parser.add_argument(
        "--telegram",
        choices=("enable", "disable", "keep"),
        default="keep",
        help=(
            "Install the Telegram bridge and its choice-question routing. 'keep' "
            "(the default) preserves the choice made by an earlier install; a "
            "first install enables it."
        ),
    )
    args = parser.parse_args()
    try:
        if args.action == "install":
            install(args.project_root, args.auto_attach, args.telegram)
        elif args.action == "telegram-status":
            print(telegram_status())
        else:
            uninstall()
    except (OSError, RuntimeError) as exc:
        parser.error(str(exc))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
