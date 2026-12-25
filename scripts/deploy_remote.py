"""Remote deployment helper executed on fv2 via ``nix run /nix/config#deploy-remote``."""

from __future__ import annotations

import argparse
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Final, Literal, Protocol

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence
    from types import FrameType

CURRENT_SYSTEM: Final[Path] = Path("/run/current-system")
SYSTEM_PROFILE: Final[Path] = Path("/nix/var/nix/profiles/system")
DEFAULT_FLAKE_DIR: Final[Path] = Path("/nix/config")
PAGER_CMD: Final[tuple[str, ...]] = ("less", "-FRX")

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


class RemoteRunner(Protocol):
    """Subprocess runner supporting optional working directory and stdout capture."""

    def __call__(
        self,
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]: ...


def _default_runner(
    args: Sequence[str],
    *,
    cwd: Path | None = None,
    capture_stdout: bool = False,
    check: bool,
) -> subprocess.CompletedProcess[bytes]:
    stdout = subprocess.PIPE if capture_stdout else None
    return subprocess.run(args, cwd=cwd, stdout=stdout, check=check)


def _default_prompt(message: str) -> str:
    return input(message)


def _install_signal_handlers() -> None:
    def _handle_signal(signum: int, _frame: FrameType | None) -> None:
        raise SystemExit(128 + signum)

    for sig in (signal.SIGHUP, signal.SIGTERM):
        _ = signal.signal(sig, _handle_signal)


def _confirm_apply(action: DeployAction, prompt_fn: Callable[[str], str]) -> bool:
    print("----------------------------------------------------")
    try:
        reply = prompt_fn(f"Do you want to apply this configuration ({action})? [y/N] ")
    except EOFError, KeyboardInterrupt:
        print()
        return False
    return reply.strip().lower() in {"y", "yes"}


def _display_diff(
    diff_bytes: bytes,
    *,
    tmp_dir: Path,
    runner: RemoteRunner,
    is_tty: bool,
) -> None:
    """Display ``nix-diff`` output in a seekable pager on a TTY, or stdout otherwise."""
    if not diff_bytes.strip():
        print("No differences between current system and new build.")
        return

    if is_tty:
        diff_file = tmp_dir / "nix-diff.out"
        _ = diff_file.write_bytes(diff_bytes)
        _ = runner([*PAGER_CMD, str(diff_file)], check=True)
        return

    _ = sys.stdout.buffer.write(diff_bytes)
    _ = sys.stdout.buffer.flush()


def _activate_built_system(
    built_system: Path,
    *,
    action: DeployAction,
    system_profile: Path,
    runner: RemoteRunner,
) -> None:
    """Set ``system_profile`` to ``built_system`` and run ``switch-to-configuration``."""
    if not (built_system / "nixos-version").is_file():
        raise FileNotFoundError(
            f"Built path {built_system} is missing nixos-version; refusing to activate."
        )
    switch_bin = built_system / "bin" / "switch-to-configuration"
    if not switch_bin.is_file():
        raise FileNotFoundError(
            f"Built path {built_system} is missing bin/switch-to-configuration."
        )

    _ = runner(
        ["nix-env", "-p", str(system_profile), "--set", str(built_system)],
        check=True,
    )
    _ = runner(
        [*SYSTEMD_RUN_PREFIX, str(switch_bin), action],
        check=True,
    )


def run_remote_deploy(
    flake_dir: Path,
    *,
    action: DeployAction,
    current_system: Path = CURRENT_SYSTEM,
    system_profile: Path = SYSTEM_PROFILE,
    runner: RemoteRunner = _default_runner,
    prompt_fn: Callable[[str], str] = _default_prompt,
    is_tty: bool | None = None,
) -> int:
    """Build ``flake_dir``, page ``nix-diff``, prompt, and activate that exact closure."""
    if not (flake_dir / "flake.nix").is_file():
        raise FileNotFoundError(f"Expected flake.nix inside {flake_dir}")

    interactive = sys.stdout.isatty() if is_tty is None else is_tty

    # Keep the temporary build link alive as a GC root until activation finishes.
    with tempfile.TemporaryDirectory(prefix="nixos-deploy.") as tmp_name:
        tmp_dir = Path(tmp_name)
        result_link = tmp_dir / "result"

        print("Building configuration...")
        _ = runner(
            ["nixos-rebuild", "build", "--flake", str(flake_dir), "--no-update-lock-file"],
            cwd=tmp_dir,
            check=True,
        )

        if not result_link.exists():
            raise FileNotFoundError(f"nixos-rebuild build did not produce {result_link}")

        built_system = result_link.resolve()

        print("Generating diff...")
        diff_res = runner(
            [
                "nix-diff",
                str(current_system),
                str(built_system),
                "--color",
                "always",
                "--skip-already-compared",
                "--context",
                "3",
            ],
            capture_stdout=True,
            check=True,
        )
        _display_diff(
            diff_res.stdout or b"",
            tmp_dir=tmp_dir,
            runner=runner,
            is_tty=interactive,
        )

        if not _confirm_apply(action, prompt_fn):
            print(">> Deployment aborted by user.")
            return 1

        print(">> Applying configuration...")
        _activate_built_system(
            built_system,
            action=action,
            system_profile=system_profile,
            runner=runner,
        )

    print(">> Temporary build link removed.")
    print(">> Deployment successfully finished!")
    return 0


class _CliArgs(argparse.Namespace):
    flake: Path
    action: DeployAction


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Build, diff, confirm, and apply a NixOS flake on the target host."
    )
    _ = parser.add_argument(
        "--flake",
        type=Path,
        default=DEFAULT_FLAKE_DIR,
        help="Path to the NixOS flake directory on the host.",
    )
    _ = parser.add_argument(
        "--action",
        choices=("switch", "boot"),
        default="switch",
        help="NixOS activation action to run after confirmation.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for ``deploy-remote``."""
    _install_signal_handlers()
    args = _build_parser().parse_args(argv, namespace=_CliArgs())
    try:
        return run_remote_deploy(args.flake, action=args.action)
    except (FileNotFoundError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
