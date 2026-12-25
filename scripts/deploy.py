#!/usr/bin/env python3
"""Sync this repository to fv2 and run the remote build/diff/apply flow in a single SSH session."""

from __future__ import annotations

import argparse
import shlex
import shutil
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING, Final, Literal, Protocol

if TYPE_CHECKING:
    from collections.abc import Sequence

REMOTE_USER: Final[str] = "root"
REMOTE_HOST: Final[str] = "fv2.freopen.org"
REMOTE_DIR: Final[str] = "/nix/config"

RSYNC_EXCLUDES: Final[tuple[str, ...]] = (
    "flake.lock*",
    ".git/",
    "result",
    "__pycache__/",
    ".pytest_cache/",
    ".ruff_cache/",
)

DeployAction = Literal["switch", "boot"]


class CommandRunner(Protocol):
    """Subprocess execution interface for host-free unit testing."""

    def __call__(
        self, args: Sequence[str], *, check: bool
    ) -> subprocess.CompletedProcess[bytes]: ...


def _default_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(args, check=check)


def _require_binary(name: str) -> None:
    if shutil.which(name) is None:
        raise FileNotFoundError(
            f"Required binary '{name}' not found on PATH. Run ./scripts/setup_local.py first."
        )


def build_rsync_command(repo_dir: Path, *, remote_target: str, remote_dir: str) -> list[str]:
    """Construct the exact rsync argv list to sync ``repo_dir`` to the remote host."""
    return [
        "rsync",
        "-rltDvz",
        "--no-p",
        "--no-g",
        "--no-o",
        *(f"--exclude={pattern}" for pattern in RSYNC_EXCLUDES),
        "--delete",
        f"{repo_dir}/",
        f"{remote_target}:{remote_dir}",
    ]


def build_remote_ssh_command(
    *,
    remote_target: str,
    remote_dir: str,
    action: DeployAction,
) -> list[str]:
    """Construct the single-session ``ssh -t`` invocation for ``deploy-remote`` on fv2."""
    remote_argv = [
        "nix",
        "run",
        f"{remote_dir}#deploy-remote",
        "--",
        "--flake",
        remote_dir,
        "--action",
        action,
    ]
    return ["ssh", "-t", remote_target, shlex.join(remote_argv)]


def deploy(
    repo_dir: Path,
    *,
    action: DeployAction,
    remote_user: str = REMOTE_USER,
    remote_host: str = REMOTE_HOST,
    remote_dir: str = REMOTE_DIR,
    runner: CommandRunner = _default_runner,
    check_binaries: bool = True,
) -> int:
    """Sync ``repo_dir`` to ``fv2`` and execute the remote build/diff/confirm/apply helper."""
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

    _ = runner(
        build_rsync_command(repo_dir, remote_target=remote_target, remote_dir=remote_dir),
        check=True,
    )
    print("Sync complete.")

    result = runner(
        build_remote_ssh_command(
            remote_target=remote_target,
            remote_dir=remote_dir,
            action=action,
        ),
        check=False,
    )
    return result.returncode


class _CliArgs(argparse.Namespace):
    boot: bool
    repo_dir: Path


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Sync this NixOS flake to fv2, preview nix-diff, and apply."
    )
    _ = parser.add_argument(
        "--boot",
        action="store_true",
        help="Use 'nixos-rebuild boot' (apply on next reboot) instead of 'switch'.",
    )
    _ = parser.add_argument(
        "--repo-dir",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the local NixOS flake repository.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for local deployment."""
    args = _build_parser().parse_args(argv, namespace=_CliArgs())
    action: DeployAction = "boot" if args.boot else "switch"
    repo_dir = args.repo_dir.resolve()
    try:
        return deploy(repo_dir, action=action)
    except (FileNotFoundError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
