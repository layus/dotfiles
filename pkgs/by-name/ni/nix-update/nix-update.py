#!/usr/bin/env python3

"""`nix-update` command-line front-end.

The build/apply engine lives in `nix_update_lib` (standard library + `nix` and
`git` only).  This module layers on the features that assume richer
dependencies or interactivity and are *not* needed by the `./rebuild`
bootstrap: the upstream fast-forward check (network), the waybar message files
and their inotify-based watcher (inotify-tools), the status pretty-printer and
the argparse command-line interface.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import pwd
import select
import shutil
import subprocess
import sys
import tempfile
import termios
import time
import tty
from pathlib import Path

from nix_update_gc import cmd_gc
from nix_update_lib import App as CoreApp, NixUpdateError, load_state, raise_on_signals


# With auto-apply, how long an update may wait for a screen lock before waybar
# starts asking for attention.
AUTO_APPLY_GRACE = dt.timedelta(days=3)

# Unattended runs may start before the network is up, e.g. when a missed timer
# fires on resume: how often, and how many seconds apart, to try fetching.
UNATTENDED_FETCH_TRIES = 10
FETCH_RETRY_DELAY = 30

# How often, in seconds, waybar checks for changes that no event announces: a
# build that was killed, or an update that has been waiting for too long.
WAYBAR_RECHECK_DELAY = 30


def user_process_running(name: str) -> bool:
    """Whether the current user runs a process whose argv[0] basename is `name`.

    Looks at argv[0] rather than the process name, so as not to match scripts
    of the same name (their argv[0] is the interpreter).
    """
    for proc in Path("/proc").iterdir():
        if not proc.name.isdigit():
            continue
        try:
            if proc.stat().st_uid != os.getuid():
                continue
            argv0 = (proc / "cmdline").read_bytes().split(b"\0", 1)[0]
        except OSError:
            continue  # exited meanwhile
        if os.path.basename(argv0) == name.encode():
            return True
    return False


def ssh_to_https_prefix(url: str) -> tuple[str, str] | None:
    """Map an SSH remote URL to an (ssh_prefix, https_prefix) insteadOf pair.

    Handles `user@host:path` and `ssh://user@host[:port]/path`; returns None
    for anything else (HTTPS, local paths, ...).
    """
    if url.startswith("ssh://"):
        authority = url[len("ssh://"):].split("/", 1)[0]
        host = authority.rsplit("@", 1)[-1].split(":", 1)[0]
        return f"ssh://{authority}/", f"https://{host}/"
    if "://" not in url and ":" in url.split("/", 1)[0]:
        authority = url.split(":", 1)[0]
        host = authority.rsplit("@", 1)[-1]
        return f"{authority}:", f"https://{host}/"
    return None


class App(CoreApp):
    """Core engine plus the interactive / waybar / network features."""

    def sync(self, target: str, *, record_failure: bool) -> None:
        """Run ensure_up_to_date, tracking its failures in the state files.

        The error is stored next to the status rather than as a "failed"
        status, so that an update that is already built can still be applied.
        """
        try:
            self.ensure_up_to_date()
        except NixUpdateError as exc:
            if record_failure:
                self._set_sync_error(target, str(exc))
            raise
        self._set_sync_error(target, "")

    def _set_sync_error(self, target: str, error: str) -> None:
        for t in self._expand(target):
            ctx = self.resolve_target(t)
            state = self.read_state(ctx)
            if state is None:
                if not error:
                    continue
                self.write_state(ctx, "failed", error=error)
                state = self.read_state(ctx)
            if state.get("sync_error", "") == error:
                continue
            state["sync_error"] = error
            ctx.state_file.write_text(json.dumps(state), encoding="utf-8")
            self.on_state_changed()

    def ensure_up_to_date(self) -> None:
        """Fetch upstream and fast-forward the checkout before rebuilding.

        Always runs before a build/apply so we never rebuild against a stale
        checkout. Errors out when the local branch has diverged from upstream
        (a fast-forward is impossible), leaving resolution to the user.
        """
        upstream = self._git(
            "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}", check=False
        ).strip()
        if not upstream:
            print("==> No upstream tracking branch configured; skipping up-to-date check.")
            return

        print(f"==> Fetching {upstream} ...")
        # systemd sets INVOCATION_ID, but terminals may inherit it.
        unattended = "INVOCATION_ID" in os.environ and not sys.stderr.isatty()
        tries = UNATTENDED_FETCH_TRIES if unattended else 1
        for attempt in range(1, tries + 1):
            try:
                self._fetch()
                break
            except NixUpdateError:
                if attempt == tries:
                    raise
                print(f"==> Fetch failed ({attempt}/{tries}); retrying in {FETCH_RETRY_DELAY}s ...", flush=True)
                time.sleep(FETCH_RETRY_DELAY)

        local = self._git("rev-parse", "HEAD").strip()
        remote = self._git("rev-parse", "@{u}").strip()
        if local == remote:
            return

        base = self._git("merge-base", "HEAD", "@{u}").strip()
        if remote == base:
            # Local is ahead of upstream; nothing to pull.
            return
        if local != base:
            raise NixUpdateError(
                "ERROR: Local branch has diverged from upstream; cannot fast-forward.\n"
                f"Reconcile with {upstream} (rebase/merge) before rebuilding."
            )

        print(f"==> Fast-forwarding to {upstream} ...")
        rc = subprocess.run(
            ["git", "-C", str(self.flake_dir), "merge", "--ff-only", "@{u}"],
            check=False,
        ).returncode
        if rc != 0:
            raise NixUpdateError(f"ERROR: Fast-forward to {upstream} failed.")

    def _fetch(self) -> None:
        """`git fetch`, falling back to anonymous HTTPS for SSH remotes.

        Unattended runs (timers, headless hosts) usually have no SSH key or
        agent.  When the SSH fetch fails, retry once with the remote's SSH URL
        rewritten to HTTPS, which works for public repositories.
        """
        try:
            self._git("fetch", "--quiet")
            return
        except NixUpdateError as ssh_err:
            branch = self._git("symbolic-ref", "--quiet", "--short", "HEAD", check=False).strip()
            remote = self._git("config", "--get", f"branch.{branch}.remote", check=False).strip()
            url = self._git("remote", "get-url", remote, check=False).strip() if remote else ""
            rewrite = ssh_to_https_prefix(url)
            if rewrite is None:
                raise
            ssh_prefix, https_prefix = rewrite
            print(f"==> SSH fetch failed; retrying anonymously over {https_prefix} ...")
            proc = subprocess.run(
                [
                    "git", "-C", str(self.flake_dir),
                    "-c", f"url.{https_prefix}.insteadOf={ssh_prefix}",
                    "fetch", "--quiet", remote,
                ],
                env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
                check=False,
                text=True,
                stderr=subprocess.PIPE,
            )
            if proc.returncode != 0:
                raise NixUpdateError(
                    f"{ssh_err}\nHTTPS fallback also failed ({proc.returncode}):\n"
                    f"{proc.stderr.strip()}"
                ) from None

    def _status_icon(self, status: str) -> str:
        return {
            "failed": "✗",
            "dirty": "⚠",
            "building": "…",
            "ready": "⬆",
            "waiting": "⬆",
            "pending": "⏻",
            "current": "✓",
        }.get(status, "?")

    def _status_class(self, statuses: tuple[str, ...]) -> str:
        cls = "current"
        for s in statuses:
            if s == "failed":
                cls = "failed"
                break
            if s == "dirty" and cls != "failed":
                cls = "dirty"
            elif s == "building" and cls not in {"failed", "dirty"}:
                cls = "building"
            elif s == "pending" and cls not in {"failed", "dirty", "building"}:
                cls = "pending"
            elif s == "ready" and cls not in {"failed", "dirty", "building"}:
                cls = "ready"
            elif s == "waiting" and cls == "current":
                cls = "waiting"
        return cls

    # --- auto-apply -------------------------------------------------------

    def cmd_auto_apply(self, target: str) -> int:
        """Activate a ready home-manager build, if now is a good moment.

        Activation reloads sway (bars, applets, outputs), so inside a sway
        session it only happens while the screen is locked.  Run by the
        nix-update-hm-apply service, after each background build and on each
        screen lock.  Works offline: only the already-built result is used.
        """
        if target != "hm":
            raise NixUpdateError("auto-apply only supports the hm target")
        ctx = self.resolve_target(target)
        state = self.read_state(ctx)
        if state is None or state.get("status") != "ready":
            print(f"{target}: no update ready.")
            return 0
        if user_process_running("sway") and not user_process_running("swaylock"):
            print(f"{target}: update ready, waiting for the screen to be locked.")
            return 0
        if self.is_tree_dirty():
            print(f"{target}: uncommitted changes in {self.flake_dir}; not applying.")
            state["blocked"] = "uncommitted changes in the flake directory"
            ctx.state_file.write_text(json.dumps(state), encoding="utf-8")
            self.on_state_changed()
            return 0

        previous = ctx.current.resolve() if ctx.current.exists() else None
        try:
            rc = self._apply_one(target, do_rebuild=False, do_switch=False)
            error = f"activation exited with status {rc}"
        except NixUpdateError as exc:
            rc, error = 1, str(exc)
        if rc == 0:
            problem = self._check_login()
            if problem:
                rc, error = 1, f"login check failed: {problem}"
                print(f"{target}: {error}", file=sys.stderr)
                if previous is None:
                    error += "\nno previous generation to roll back to"
                else:
                    print(f"{target}: rolling back to {previous}")
                    back = subprocess.run([f"{previous}/activate"], check=False).returncode
                    error += "\nrolled back" if back == 0 else f"\nROLLBACK FAILED (status {back})"
        if rc != 0:
            self.write_state(
                ctx,
                "failed",
                result=state.get("result", ""),
                diff_summary=state.get("diff_summary", ""),
                error=f"auto-apply: {error}\nSee: journalctl --user -u nix-update-hm-apply",
                embedded_source=state.get("embedded_source", ""),
            )
        return rc

    @staticmethod
    def _check_login() -> str:
        """Check that ssh can still run commands; return the problem, or "".

        Mimics what sshd does with files managed by home-manager: run
        ~/.ssh/rc, then the login shell.  As long as `ssh host command` works,
        anything else can be repaired remotely.  Interactive startup files are
        only parsed: running them would start ssh agents and prompt for keys.
        """
        home = Path.home()
        shell = pwd.getpwuid(os.getuid()).pw_shell or "/bin/sh"
        checks = [
            ([shell, "-c", "echo login-ok"], True),
            ([shell, "-lc", "echo login-ok"], True),
        ]
        if (home / ".ssh/rc").exists():
            checks.append((["/bin/sh", str(home / ".ssh/rc")], False))
        rcfile = {"zsh": ".zshrc", "bash": ".bashrc"}.get(os.path.basename(shell))
        if rcfile and (home / rcfile).exists():
            checks.append(([shell, "-n", str(home / rcfile)], False))

        env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "SSH_TTY")}
        # Home-manager's session variables are only sourced once per session;
        # unset the guard so that the new ones are tested.
        env.pop("__HM_SESS_VARS_SOURCED", None)
        env.pop("__HM_ZSH_SESS_VARS_SOURCED", None)
        # Keep the profile from starting an agent and exporting it to systemd.
        env.setdefault("SSH_AUTH_SOCK", "/nonexistent")
        for cmd, want_marker in checks:
            # Not a pipe: a daemon inheriting it would block us forever.
            with tempfile.TemporaryFile("w+", errors="replace") as out:
                try:
                    rc = subprocess.run(
                        cmd, stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                        env=env, cwd=home, start_new_session=True, timeout=30, check=False,
                    ).returncode
                except (OSError, subprocess.TimeoutExpired) as exc:
                    return str(exc)
                out.seek(0)
                text = out.read()
            if want_marker and (rc != 0 or "login-ok" not in text):
                return f"{' '.join(cmd)} exited with status {rc}: {text.strip()[-500:]}"
            # sshd ignores the exit status of ~/.ssh/rc; only a hang matters.
            if "-n" in cmd and rc != 0:
                return f"{' '.join(cmd)}: {text.strip()[-500:]}"
        return ""

    @staticmethod
    def _display_status(name: str, state: dict[str, str]) -> str:
        """Status as shown in waybar: "waiting" is a "ready" needing no action.

        NIX_UPDATE_AUTO_APPLY is set by the package wrapper when the
        home-manager module enables auto-apply.
        """
        status = state.get("status", "unknown")
        if state.get("sync_error"):
            return "failed"
        if status != "ready" or name != "hm" or not os.environ.get("NIX_UPDATE_AUTO_APPLY"):
            return status
        try:
            since = dt.datetime.fromisoformat(state.get("ready_since") or state["timestamp"])
            age = dt.datetime.now().astimezone() - since
        except (KeyError, TypeError, ValueError):
            return status
        return "waiting" if age < AUTO_APPLY_GRACE else status

    # --- waybar -----------------------------------------------------------

    def on_state_changed(self) -> None:
        # Keep the waybar message files in sync with every state change.
        self.refresh_waybar()

    def cmd_waybar(self, scope: str = "both", watch: bool = False) -> int:
        if watch:
            return self._waybar_watch(scope)
        # One-shot: refresh the file and echo it (handy for manual testing).
        self._write_waybar(scope)
        sys.stdout.write(self._waybar_file(scope).read_text(encoding="utf-8"))
        return 0

    def _waybar_file(self, scope: str) -> Path:
        return self.state_dir / f"nix-update-waybar-{scope}.json"

    def _build_waybar_payload(self, scope: str) -> dict[str, str]:
        def read_status(name: str) -> str:
            f = self.state_dir / f"nix-update-{name}.json"
            if not f.exists():
                return "unknown"
            try:
                return self._display_status(name, load_state(f))
            except Exception:
                return "unknown"

        def read_tooltip(name: str) -> str:
            f = self.state_dir / f"nix-update-{name}.json"
            if not f.exists():
                return f"{name}: no data"
            try:
                data = load_state(f)
                status = self._display_status(name, data)
                tip = f"{name}: {status} ({data.get('timestamp', '')})"
                if data.get("sync_error"):
                    tip += "\ncould not update the checkout: " + data["sync_error"]
                if data.get("blocked"):
                    tip += f"\nnot applied: {data['blocked']}"
                elif status == "waiting":
                    tip += "\nwill apply when the screen is locked"
                diff = data.get("diff_summary") or ""
                err = data.get("error") or ""
                if diff:
                    tip += "\n" + diff
                if err and data.get("status") == "failed":
                    tip += "\nerror: " + err
                return tip
            except Exception:
                return f"{name}: invalid state"

        nixos_status = read_status("os")
        hm_status = read_status("hm")

        if scope == "os":
            return {
                "text": f"❄{self._status_icon(nixos_status)}",
                "tooltip": read_tooltip("os"),
                "class": self._status_class((nixos_status,)),
            }
        if scope == "hm":
            return {
                "text": f"🏠{self._status_icon(hm_status)}",
                "tooltip": read_tooltip("hm"),
                "class": self._status_class((hm_status,)),
            }
        return {
            "text": f"❄{self._status_icon(nixos_status)} 🏠{self._status_icon(hm_status)}",
            "tooltip": read_tooltip("os") + "\n" + read_tooltip("hm"),
            "class": self._status_class((nixos_status, hm_status)),
        }

    def _write_waybar(self, scope: str) -> None:
        """Write the rendered waybar message for `scope` to its file.

        Written in place: waybar (and our own watcher) only read on the
        `close_write` inotify event, so they never observe a partial line.
        """
        self._waybar_file(scope).write_text(self._waybar_line(scope), encoding="utf-8")

    def _waybar_line(self, scope: str) -> str:
        return json.dumps(self._build_waybar_payload(scope)) + "\n"

    def _recheck_waybar(self, scope: str) -> None:
        """Rewrite the message file if it is outdated.  Best-effort."""
        try:
            if self._waybar_file(scope).read_text(encoding="utf-8") != self._waybar_line(scope):
                self._write_waybar(scope)
        except OSError:
            pass

    def refresh_waybar(self) -> None:
        """Update every waybar message file. Best-effort: never fails a build."""
        for scope in ("os", "hm", "both"):
            try:
                self._write_waybar(scope)
            except Exception:
                pass

    def _waybar_watch(self, scope: str) -> int:
        """Continuous waybar module: emit the message file, then re-emit on change.

        A one-shot `inotifywait` would race: a write landing between our read
        and the next wait call would go unnoticed. Instead we start
        `inotifywait -m` (monitor mode) *before* the first read, so the watch is
        already established when we emit. Each event then triggers a re-emit,
        and a burst of writes is drained into a single emit of the latest value.
        Without events, the message is still recomputed from time to time.
        Falls back to slow polling when inotifywait is unavailable.
        """
        f = self._waybar_file(scope)

        def emit() -> None:
            try:
                line = f.read_text(encoding="utf-8").strip()
            except FileNotFoundError:
                self._write_waybar(scope)
                line = f.read_text(encoding="utf-8").strip()
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

        inotifywait = shutil.which("inotifywait")
        if not inotifywait:
            self._write_waybar(scope)
            emit()
            while True:
                time.sleep(5)
                self._recheck_waybar(scope)
                emit()

        # The file must exist before inotifywait can watch it. Our writer edits
        # the file in place (no inode swap), so watching the file directly is
        # safe and survives across writes.
        self._write_waybar(scope)
        # inotifywait ignores SIGPIPE, so it would outlive us forever if we got
        # killed. setpriv has the kernel terminate it when we die.
        proc = subprocess.Popen(
            ["setpriv", "--pdeathsig", "TERM", inotifywait, "-m", "-q", "-e", "close_write", str(f)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        try:
            # Monitor is now live; emit the current value. Any write that raced
            # the startup above is reflected here, and any write from now on
            # produces an event we consume below -- so nothing is missed.
            emit()
            assert proc.stdout is not None
            events = proc.stdout.fileno()
            while True:
                if not select.select([events], [], [], WAYBAR_RECHECK_DELAY)[0]:
                    self._recheck_waybar(scope)  # a rewrite is an event too
                    continue
                # Takes all the queued events at once, so a burst collapses
                # into one emit of the latest file contents.
                if not os.read(events, 65536):
                    break
                emit()
        finally:
            proc.terminate()
        return 0

    # --- status -----------------------------------------------------------

    def cmd_status(self, scope: str = "both", show_commands: bool = True) -> int:
        print()
        print("+---------------------------+")
        print("|     nix-update status     |")
        print("+---------------------------+")
        print()

        targets = self._expand(scope) if scope == "both" else (scope,)

        for target in targets:
            ctx = self.resolve_target(target)
            print(f"--- {target} ---")
            state = self.read_state(ctx)
            if state is None:
                print("  No data (no builds have run yet)")
                print()
                continue

            status = state.get("status", "")
            timestamp = state.get("timestamp", "")
            result = state.get("result", "")
            diff_summary = state.get("diff_summary", "")
            error = state.get("error", "")

            print(f"  Status:    {status}")
            print(f"  Timestamp: {timestamp}")
            if state.get("sync_error"):
                print("  Could not update the checkout:")
                for line in state["sync_error"].splitlines():
                    print(f"    {line}")
            if status in {"ready", "pending"} and result:
                print(f"  Result:    {result}")
            if status == "pending":
                print("  (will activate on next boot)")

            if diff_summary:
                print("\n  Changes:")
                for line in diff_summary.splitlines():
                    print(f"    {line}")

            if status == "failed" and error:
                print("\n  Error (last 20 lines):")
                for line in error.splitlines():
                    print(f"    {line}")
                print(f"\n  Full log: {ctx.log_file}")

            print()

        if not show_commands:
            return 0

        print("--- Commands ---")
        print("  nix-update <os|hm|both> build")
        print("  nix-update <os|hm|both> apply [--rebuild]")
        print("  nix-update <os|hm|both> switch [--rebuild]")
        print("  nix-update hm auto-apply")
        print("  nix-update <os|hm> gc [--dry-run]")
        print("  nix-update <os|hm|both> status")
        print("  nix-update <os|hm|both> waybar [--watch]")
        print("  nix-update <os|hm> waybar --curses")
        print()
        return 0

    # --- motd --------------------------------------------------------------

    def cmd_motd(self, scope: str) -> int:
        """Print a one-line MOTD with icons and status words."""
        targets = self._expand(scope) if scope == "both" else (scope,)
        parts = []
        for target in targets:
            ctx = self.resolve_target(target)
            state = self.read_state(ctx)
            if state is None:
                status = "unknown"
            else:
                status = self._display_status(target, state)
            icon = self._status_icon(status)
            label = "❄" if target == "os" else "🏠"
            parts.append(f"{label}{icon} {status}")
        if parts:
            print(" - ".join(parts))
        return 0

    # --- interactive REPL (waybar click target) ---------------------------

    def cmd_curses(self, scope: str) -> int:
        """Minimal interactive loop for a single target (hm or os).

        A "glorified REPL": shows the current status, then offers build / apply
        / (os only) switch via an arrow-key menu, runs the chosen action with
        streaming output, and loops -- reprinting the status each time.  Not
        real curses; just raw-mode key reading so it works in any terminal
        opened by the waybar click.  Falls back to a typed prompt when stdin is
        not a tty.
        """
        if scope not in ("hm", "os"):
            raise NixUpdateError("--curses requires a single target: os or hm")

        # (label, action) -- action takes no args and returns an rc.
        actions: list[tuple[str, "callable"]] = [
            ("build", lambda: self._guarded(scope, lambda: self.cmd_build(scope), building=True)),
            ("apply", lambda: self._guarded(scope, lambda: self.cmd_apply(scope, do_rebuild=False, do_switch=False))),
        ]
        if scope == "os":
            actions.append(
                ("switch", lambda: self._guarded(scope, lambda: self.cmd_switch(scope, do_rebuild=False)))
            )

        # Default to the most effectful action: switch (os) / apply (hm).
        default_label = "switch" if scope == "os" else "apply"
        selected = next(i for i, (label, _) in enumerate(actions) if label == default_label)

        title = {"hm": "home-manager", "os": "NixOS"}[scope]
        while True:
            self.cmd_status(scope, show_commands=False)
            selected = self._select_action(title, [label for label, _ in actions], selected)
            if selected is None:
                print()
                return 0

            label, fn = actions[selected]
            print(f"\n=== running {label} ===")
            try:
                fn()
            except NixUpdateError as exc:
                print(str(exc), file=sys.stderr)
            print()

    def _select_action(self, title: str, labels: list[str], default: int) -> "int | None":
        """Render an arrow-key menu and return the chosen index, or None to quit.

        Up/Down (or k/j) move the highlight, Enter runs the selection, a label's
        initial letter jumps to it, and q / Esc / Ctrl-C quit.  When stdin is
        not interactive, fall back to a plain typed prompt.
        """
        if not (sys.stdin.isatty() and sys.stdout.isatty()):
            return self._select_action_plain(title, labels, default)

        sel = default
        n = len(labels)
        print(f"=== {title} ===  (\u2191/\u2193 choose, Enter run, q quit)")
        rendered = False
        while True:
            if rendered:
                sys.stdout.write(f"\x1b[{n}A")  # move cursor back up over the menu
            rendered = True
            for i, label in enumerate(labels):
                marker = "\u2192" if i == sel else " "
                line = f" {marker} {label}"
                if i == sel:
                    line = f"\x1b[7m{line}\x1b[0m"
                sys.stdout.write(f"\x1b[2K{line}\n")
            sys.stdout.flush()

            key = self._read_key()
            if key in ("\x1b[A", "k"):
                sel = (sel - 1) % n
            elif key in ("\x1b[B", "j"):
                sel = (sel + 1) % n
            elif key in ("\r", "\n"):
                return sel
            elif key in ("q", "\x1b", "\x03", "\x04"):
                return None
            elif len(key) == 1:
                for i, label in enumerate(labels):
                    if label[:1].lower() == key.lower():
                        sel = i
                        break

    @staticmethod
    def _select_action_plain(title: str, labels: list[str], default: int) -> "int | None":
        keymap = {label[:1].lower(): i for i, label in enumerate(labels)}
        menu = "  ".join(f"[{label[:1]}] {label}" for label in labels)
        default_key = labels[default][:1]
        while True:
            print(f"=== {title} === {menu}  [q] quit")
            try:
                choice = input(f"> (default {default_key}) ").strip().lower()
            except (EOFError, KeyboardInterrupt):
                print()
                return None
            if not choice:
                return default
            if choice in ("q", "quit", "exit"):
                return None
            if choice in keymap:
                return keymap[choice]
            print(f"Unknown choice: {choice!r}\n")

    @staticmethod
    def _read_key() -> str:
        """Read one keypress in raw mode, decoding arrow-key escape sequences."""
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        try:
            tty.setraw(fd)
            ch = os.read(fd, 1).decode(errors="ignore")
            if ch == "\x1b":
                # Pull any immediately-available continuation bytes (e.g. "[A").
                ready, _, _ = select.select([fd], [], [], 0.01)
                if ready:
                    ch += os.read(fd, 2).decode(errors="ignore")
            return ch
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)

    def _guarded(self, scope: str, fn, *, building: bool = False) -> int:
        """Run an action behind the same up-to-date check as the CLI does."""
        self.sync(scope, record_failure=building)
        return fn()



def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="nix-update",
        add_help=True,
        usage="%(prog)s [--flake-dir PATH] <os|hm|both> [build|apply|switch|auto-apply|gc|status|waybar] [options]",
    )
    parser.add_argument("--flake-dir", default=str(Path.home() / ".config/nixpkgs"), help="Path to the flake directory")
    parser.add_argument("target", help="os|hm|both")
    parser.add_argument("subcmd", nargs="?", default="apply")
    parser.add_argument("rest", nargs=argparse.REMAINDER)
    return parser.parse_args(argv)


def parse_flags(rest: list[str], allowed: set[str]) -> tuple[bool, bool]:
    do_rebuild = False
    do_switch = False
    for flag in rest:
        if flag == "--rebuild" and "rebuild" in allowed:
            do_rebuild = True
        elif flag == "--switch" and "switch" in allowed:
            do_switch = True
        else:
            raise NixUpdateError(f"Unknown flag: {flag}")
    return do_rebuild, do_switch


def main(argv: list[str]) -> int:
    ns = parse_args(argv)
    if ns.subcmd == "gc":
        # Needs no flake, so it also works as root.
        if unknown := set(ns.rest) - {"--dry-run"}:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(sorted(unknown))}")
        return cmd_gc(ns.target, dry_run="--dry-run" in ns.rest)

    app = App(Path(ns.flake_dir).expanduser())

    target = ns.target
    subcmd = ns.subcmd
    rest = ns.rest

    if target not in {"os", "hm", "both"}:
        raise NixUpdateError(f"Unknown target: {target}")

    if subcmd == "build":
        if rest:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(rest)}")
        app.sync(target, record_failure=True)
        return app.cmd_build(target)
    if subcmd == "apply":
        do_rebuild, do_switch = parse_flags(rest, {"rebuild", "switch"})
        app.sync(target, record_failure=do_rebuild)
        return app.cmd_apply(target, do_rebuild, do_switch)
    if subcmd == "switch":
        do_rebuild, _ = parse_flags(rest, {"rebuild"})
        app.sync(target, record_failure=do_rebuild)
        return app.cmd_switch(target, do_rebuild)
    if subcmd == "auto-apply":
        if rest:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(rest)}")
        return app.cmd_auto_apply(target)
    if subcmd == "status":
        if rest:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(rest)}")
        return app.cmd_status(target)
    if subcmd == "motd":
        if rest:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(rest)}")
        return app.cmd_motd(target)
    if subcmd == "waybar":
        watch = False
        curses = False
        extra = list(rest)
        if "--watch" in extra:
            watch = True
            extra.remove("--watch")
        if "--curses" in extra:
            curses = True
            extra.remove("--curses")
        if extra:
            raise NixUpdateError(f"Unknown argument(s): {' '.join(extra)}")
        if watch and curses:
            raise NixUpdateError("--watch and --curses are mutually exclusive.")
        if curses:
            return app.cmd_curses(target)
        return app.cmd_waybar(target, watch=watch)

    raise NixUpdateError(f"Unknown command: {subcmd}")


if __name__ == "__main__":
    raise_on_signals()
    try:
        raise SystemExit(main(sys.argv[1:]))
    except NixUpdateError as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
