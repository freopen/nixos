#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.14"
# dependencies = [
#     "cyclopts>=5,<6",
#     "plumbum>=2,<3",
# ]
# ///
"""Sync this repository to fv2, build, diff locally, confirm, and activate over SSH."""

from __future__ import annotations

import contextlib
import shlex
import shutil
import signal
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Annotated, Final, Literal, cast

from cyclopts import App, Parameter
from plumbum import FG, ProcessExecutionError, SshMachine, local

if TYPE_CHECKING:
    from collections.abc import Callable, Generator, Sequence
    from types import FrameType

    from plumbum.machines.local import LocalMachine

REMOTE_USER: Final[str] = "root"
REMOTE_HOST: Final[str] = "fv2.freopen.org"
REMOTE_DIR: Final[str] = "/nix/config"
CURRENT_SYSTEM: Final[str] = "/run/current-system"
SYSTEM_PROFILE: Final[str] = "/nix/var/nix/profiles/system"
NIXOS_SW_BIN: Final[str] = "/run/current-system/sw/bin"
PAGER_CMD: Final[tuple[str, ...]] = ("less", "-FRX")
DEFAULT_REPO_DIR: Final[Path] = Path(__file__).resolve().parent.parent

RSYNC_EXCLUDES: Final[tuple[str, ...]] = (
    "flake.lock*",
    ".git/",
    "result",
    "__pycache__/",
    ".pytest_cache/",
    ".ruff_cache/",
)

SYSTEMD_RUN_PREFIX: Final[tuple[str, ...]] = (
    "systemd-run",
    "-E",
    "LOCALE_ARCHIVE",
    "--collect",
    "--no-ask-password",
    "--quiet",
    "--service-type=exec",
    "--unit=nixos-rebuild-switch-to-configuration",
    "--pipe",
)

DeployAction = Literal["switch", "boot"]
type PlumbumMachine = SshMachine | LocalMachine


def _install_signal_handlers() -> None:
    def _handle_signal(signum: int, _frame: FrameType | None) -> None:
        raise SystemExit(128 + signum)

    for sig in (signal.SIGHUP, signal.SIGTERM):
        _ = signal.signal(sig, _handle_signal)


def _require_binary(name: str) -> None:
    if shutil.which(name) is None:
        raise FileNotFoundError(
            f"Required binary '{name}' not found on PATH. Run ./scripts/setup_local.py first."
        )


def build_rsync_args(
    repo_dir: Path,
    *,
    remote_target: str,
    remote_dir: str,
    ssh_opts: Sequence[str] = (),
) -> list[str]:
    """Construct the rsync arguments to sync ``repo_dir`` to the remote host."""
    args: list[str] = [
        "-rltDvz",
        "--no-p",
        "--no-g",
        "--no-o",
        *(f"--exclude={pattern}" for pattern in RSYNC_EXCLUDES),
        "--delete",
    ]
    if ssh_opts:
        args.extend(["-e", shlex.join(["ssh", *ssh_opts])])
    args.extend([f"{repo_dir}/", f"{remote_target}:{remote_dir}"])
    return args


def _confirm_apply(action: DeployAction, prompt_fn: Callable[[str], str]) -> bool:
    print("----------------------------------------------------")
    try:
        reply = prompt_fn(f"Do you want to apply this configuration ({action})? [y/N] ")
    except EOFError, KeyboardInterrupt:
        print()
        return False
    return reply.strip().lower() in {"y", "yes"}


def _display_diff(diff_text: str, *, is_tty: bool) -> None:
    """Display ``nix-diff`` output in a local seekable pager on a TTY, or stdout otherwise."""
    if not diff_text.strip():
        print("No differences between current system and new build.")
        return

    if is_tty:
        with tempfile.TemporaryDirectory(prefix="fv2-diff.") as tmp_name:
            diff_file = Path(tmp_name) / "nix-diff.out"
            _ = diff_file.write_text(diff_text, encoding="utf-8")
            _ = local[PAGER_CMD[0]][*PAGER_CMD[1:], str(diff_file)] & FG
        return

    print(diff_text, end="", flush=True)


def _activate_built_system(
    remote: PlumbumMachine,
    built_system: str,
    *,
    action: DeployAction,
    system_profile: str,
) -> None:
    """Set ``system_profile`` to ``built_system`` and run ``switch-to-configuration``."""
    closure = remote.path(built_system)
    if not (closure / "nixos-version").is_file():
        raise FileNotFoundError(
            f"Built path {built_system} is missing nixos-version; refusing to activate."
        )
    switch_bin = closure / "bin" / "switch-to-configuration"
    if not switch_bin.is_file():
        raise FileNotFoundError(
            f"Built path {built_system} is missing bin/switch-to-configuration."
        )

    _ = remote["nix-env"]["-p", system_profile, "--set", built_system] & FG
    _ = remote[SYSTEMD_RUN_PREFIX[0]][*SYSTEMD_RUN_PREFIX[1:], str(switch_bin), action] & FG


def deploy_on_remote(
    remote: PlumbumMachine,
    *,
    flake_dir: str,
    action: DeployAction,
    current_system: str = CURRENT_SYSTEM,
    system_profile: str = SYSTEM_PROFILE,
    prompt_fn: Callable[[str], str] = input,
    is_tty: bool | None = None,
) -> int:
    """Build ``flake_dir`` on ``remote``, page ``nix-diff`` locally, confirm, and activate."""
    interactive = sys.stdout.isatty() if is_tty is None else is_tty

    # Keep the temporary build link alive on fv2 as a GC root until activation finishes.
    with remote.tempdir() as tmp_dir:
        result_link = tmp_dir / "result"

        print("Building configuration...")
        with remote.cwd(str(tmp_dir)):
            _ = remote["nixos-rebuild"]["build", "--flake", flake_dir, "--no-update-lock-file"] & FG

        if not result_link.exists():
            raise FileNotFoundError(f"nixos-rebuild build did not produce {result_link}")

        built_system = remote["readlink"]["-f", str(result_link)]().strip()

        print("Generating diff...")
        diff_text = remote["nix-diff"][
            current_system,
            built_system,
            "--color",
            "always",
            "--skip-already-compared",
            "--context",
            "3",
        ]()
        _display_diff(diff_text, is_tty=interactive)

        if not _confirm_apply(action, prompt_fn):
            print(">> Deployment aborted by user.")
            return 1

        print(">> Applying configuration...")
        _activate_built_system(
            remote,
            built_system,
            action=action,
            system_profile=system_profile,
        )

    print(">> Temporary build link removed.")
    print(">> Deployment successfully finished!")
    return 0


@contextlib.contextmanager
def _open_ssh_session(
    *,
    remote_user: str,
    remote_host: str,
) -> Generator[tuple[list[str], SshMachine]]:
    """Open an interactive ControlMaster first, then share it across rsync and SshMachine."""
    with tempfile.TemporaryDirectory(prefix="fv2-ssh.") as ctrl_dir:
        ctrl_path = Path(ctrl_dir) / "s"
        target = f"{remote_user}@{remote_host}"
        # Authenticate interactively on the user's TTY (host key, passphrase, FIDO2 PIN)
        # before SshMachine attaches with piped stdin.
        _ = (
            local["ssh"][
                "-MNf",
                "-o",
                f"ControlPath={ctrl_path}",
                "-o",
                "ControlPersist=60",
                target,
            ]
            & FG
        )
        ssh_opts = [
            "-o",
            "ControlMaster=no",
            "-o",
            f"ControlPath={ctrl_path}",
            "-o",
            "BatchMode=yes",
        ]
        try:
            with SshMachine(remote_host, user=remote_user, ssh_opts=ssh_opts) as remote:
                # Non-interactive SSH shells on NixOS may omit /run/current-system/sw/bin from PATH.
                remote_path = remote.env.get("PATH", "")
                if NIXOS_SW_BIN not in remote_path.split(":"):
                    remote.env["PATH"] = (
                        f"{NIXOS_SW_BIN}:{remote_path}" if remote_path else NIXOS_SW_BIN
                    )
                yield ssh_opts, remote
        finally:
            _ = local["ssh"]["-O", "exit", "-o", f"ControlPath={ctrl_path}", target].run(
                retcode=None
            )


def deploy(
    repo_dir: Path,
    *,
    action: DeployAction,
    remote_user: str = REMOTE_USER,
    remote_host: str = REMOTE_HOST,
    remote_dir: str = REMOTE_DIR,
    remote: PlumbumMachine | None = None,
    prompt_fn: Callable[[str], str] = input,
    is_tty: bool | None = None,
    check_binaries: bool = True,
) -> int:
    """Sync ``repo_dir`` to ``fv2`` and run the build/diff/confirm/activate flow over SSH."""
    if not (repo_dir / "flake.nix").is_file():
        raise FileNotFoundError(f"Expected flake.nix inside repository directory: {repo_dir}")

    if check_binaries:
        _require_binary("rsync")
        _require_binary("ssh")

    if action == "boot":
        print(">> Mode selected: BOOT (will apply on next restart)")

    remote_target = f"{remote_user}@{remote_host}"
    print(f"Syncing local directory: {repo_dir}")
    print(f"To remote: {remote_target}:{remote_dir}")

    session_cm: contextlib.AbstractContextManager[tuple[list[str], PlumbumMachine]] = (
        contextlib.nullcontext(([], remote))
        if remote is not None
        else _open_ssh_session(remote_user=remote_user, remote_host=remote_host)
    )
    with session_cm as (ssh_opts, target_remote):
        rsync_args = build_rsync_args(
            repo_dir,
            remote_target=remote_target,
            remote_dir=remote_dir,
            ssh_opts=ssh_opts,
        )
        _ = local["rsync"][*rsync_args] & FG
        print("Sync complete.")
        return deploy_on_remote(
            target_remote,
            flake_dir=remote_dir,
            action=action,
            prompt_fn=prompt_fn,
            is_tty=is_tty,
        )


app = App(
    name="deploy",
    help="Sync this NixOS flake to fv2, preview nix-diff locally, and apply.",
)


@app.default
def cli(
    *,
    boot: Annotated[bool, Parameter(negative="")] = False,
    repo_dir: Path = DEFAULT_REPO_DIR,
) -> int:
    """Sync this NixOS flake to fv2, preview nix-diff locally, and apply.

    Parameters
    ----------
    boot:
        Use ``boot`` (apply on next reboot) instead of ``switch``.
    repo_dir:
        Path to the local NixOS flake repository.
    """
    action: DeployAction = "boot" if boot else "switch"
    return deploy(repo_dir.resolve(), action=action)


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for local deployment."""
    _install_signal_handlers()
    try:
        tokens = list(argv) if argv is not None else None
        result = cast("object", app(tokens, result_action="return_value"))  # pyright: ignore[reportAny]
    except (FileNotFoundError, ProcessExecutionError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return result if isinstance(result, int) else 0


if __name__ == "__main__":
    raise SystemExit(main())
