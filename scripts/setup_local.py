#!/usr/bin/env python3
"""Install missing local dependencies via Homebrew for host operator scripts.

Intentionally stdlib-only and Python 3.9+-compatible at runtime so this bootstrap
script can install ``uv`` (and other tools) on a fresh host before ``uv`` exists.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from typing import TYPE_CHECKING, Final

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

# (binary_name, homebrew_formula) pairs installed via Homebrew only if not already on PATH.
HOMEBREW_TOOLS: Final[tuple[tuple[str, str], ...]] = (
    ("uv", "uv"),
    ("rage", "rage"),
    ("rsync", "rsync"),
)
REQUIRED_BINARIES: Final[tuple[str, ...]] = ("uv", "ssh", "rsync", "rage")


class SetupError(RuntimeError):
    """Raised when Homebrew or required host binaries are unavailable."""


def setup_local_dependencies(
    *,
    dry_run: bool = False,
    homebrew_tools: Sequence[tuple[str, str]] = HOMEBREW_TOOLS,
    required_binaries: Sequence[str] = REQUIRED_BINARIES,
    which: Callable[[str], str | None] = shutil.which,
) -> list[str]:
    """Install any missing tools from Homebrew and verify all required host binaries exist.

    Tools already present on ``PATH`` (whether from the OS or Homebrew) are skipped.
    Returns the list of formulae installed (or that would be installed in ``dry_run`` mode).
    """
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
        _ = subprocess.run(cmd, check=True)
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


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for host dependency setup."""
    parser = argparse.ArgumentParser(
        description="Install missing Homebrew dependencies expected by local scripts."
    )
    _ = parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the Homebrew packages that would be installed without running brew install.",
    )
    args = parser.parse_args(argv, namespace=_CliArgs())
    try:
        _ = setup_local_dependencies(dry_run=args.dry_run)
    except (SetupError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
