#!/usr/bin/env python3
"""Install missing local dependencies via Homebrew for host operator scripts."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from typing import TYPE_CHECKING, Final, Protocol

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

# (binary_name, homebrew_formula) pairs installed via Homebrew only if not already on PATH.
HOMEBREW_TOOLS: Final[tuple[tuple[str, str], ...]] = (
    ("rage", "rage"),
    ("rsync", "rsync"),
)
REQUIRED_BINARIES: Final[tuple[str, ...]] = ("python3", "ssh", "rsync", "rage")
MIN_PYTHON_VERSION: Final[tuple[int, int]] = (3, 14)


class SetupError(RuntimeError):
    """Raised when Homebrew or required host binaries are unavailable."""


class BrewRunner(Protocol):
    """Subprocess runner for invoking Homebrew."""

    def __call__(self, args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]: ...


def _default_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, check=check, text=True, capture_output=False)


def setup_local_dependencies(
    *,
    dry_run: bool = False,
    homebrew_tools: Sequence[tuple[str, str]] = HOMEBREW_TOOLS,
    required_binaries: Sequence[str] = REQUIRED_BINARIES,
    which: Callable[[str], str | None] = shutil.which,
    runner: BrewRunner = _default_runner,
    python_version: tuple[int, int] = (sys.version_info.major, sys.version_info.minor),
) -> list[str]:
    """Install any missing tools from Homebrew and verify all required host binaries exist.

    Tools already present on ``PATH`` (whether from the OS or Homebrew) are skipped.
    Returns the list of formulae installed (or that would be installed in ``dry_run`` mode).
    """
    if python_version < MIN_PYTHON_VERSION:
        min_ver = f"{MIN_PYTHON_VERSION[0]}.{MIN_PYTHON_VERSION[1]}"
        got_ver = f"{python_version[0]}.{python_version[1]}"
        raise SetupError(f"Python {min_ver}+ is required (found {got_ver}).")

    missing_formulae = [formula for binary, formula in homebrew_tools if which(binary) is None]

    if missing_formulae:
        brew_path = which("brew")
        if brew_path is None:
            raise SetupError("Homebrew ('brew') not found on PATH. Install Homebrew first.")
        cmd = [brew_path, "install", *missing_formulae]
        if dry_run:
            print(f"[dry-run] Would run: {' '.join(cmd)}")
            return missing_formulae
        print(f"Installing Homebrew packages: {', '.join(missing_formulae)}")
        _ = runner(cmd, check=True)
    else:
        binaries = ", ".join(binary for binary, _ in homebrew_tools)
        print(f"All dependencies already available on PATH: {binaries}")

    if not dry_run:
        missing_bins = [binary for binary in required_binaries if which(binary) is None]
        if missing_bins:
            raise SetupError(
                f"Required host binaries still missing on PATH: {', '.join(missing_bins)}"
            )
        print(f"Verified required host binaries: {', '.join(required_binaries)}")

    return missing_formulae


class _CliArgs(argparse.Namespace):
    dry_run: bool


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Install missing Homebrew dependencies expected by local scripts."
    )
    _ = parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the Homebrew packages that would be installed without running brew install.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for host dependency setup."""
    args = _build_parser().parse_args(argv, namespace=_CliArgs())
    try:
        _ = setup_local_dependencies(dry_run=args.dry_run)
    except (SetupError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
