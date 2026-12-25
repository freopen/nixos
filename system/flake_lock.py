"""Atomic backup, refresh, pruning, and rollback for /nix/config/flake.lock."""

from __future__ import annotations

import argparse
import datetime
import os
import shutil
import signal
import subprocess
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Final

if TYPE_CHECKING:
    from collections.abc import Sequence
    from types import FrameType

DEFAULT_FLAKE_DIR: Final[Path] = Path("/nix/config")
LOCK_FILENAME: Final[str] = "flake.lock"
BACKUP_PREFIX: Final[str] = "flake.lock.bak."
MAX_BACKUPS: Final[int] = 5
LEGACY_DATE_LEN: Final[int] = 10
TIMESTAMP_FMT: Final[str] = "%Y-%m-%dT%H-%M-%SZ"


def _install_signal_handlers() -> None:
    def _handle_signal(signum: int, _frame: FrameType | None) -> None:
        raise SystemExit(128 + signum)

    for sig in (signal.SIGHUP, signal.SIGTERM):
        _ = signal.signal(sig, _handle_signal)


def _copy_file_atomic(src: Path, dst: Path) -> None:
    """Copy ``src`` to ``dst`` atomically, preserving mode, timestamps, and ownership."""
    src_stat = src.stat()
    fd, tmp_name = tempfile.mkstemp(dir=dst.parent, prefix=f".{dst.name}.", suffix=".tmp")
    tmp_path = Path(tmp_name)
    try:
        with src.open("rb") as in_f, os.fdopen(fd, "wb") as out_f:
            shutil.copyfileobj(in_f, out_f)
            out_f.flush()
            os.fsync(out_f.fileno())
        shutil.copystat(src, tmp_path)
        if os.geteuid() == 0:
            os.chown(tmp_path, src_stat.st_uid, src_stat.st_gid)
        _ = tmp_path.replace(dst)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def _parse_backup_timestamp(suffix: str) -> datetime.datetime | None:
    """Parse ``YYYY-MM-DDTHH-MM-SSZ`` or legacy ``YYYY-MM-DD`` backup suffixes."""
    if len(suffix) == LEGACY_DATE_LEN:
        try:
            day = datetime.date.fromisoformat(suffix)
        except ValueError:
            return None
        return datetime.datetime(day.year, day.month, day.day, tzinfo=datetime.UTC)
    try:
        return datetime.datetime.strptime(suffix, TIMESTAMP_FMT).replace(tzinfo=datetime.UTC)
    except ValueError:
        return None


def list_dated_backups(flake_dir: Path) -> list[tuple[datetime.datetime, Path]]:
    """Return existing valid ``flake.lock.bak.*`` files sorted oldest to newest."""
    backups: list[tuple[datetime.datetime, Path]] = []
    for entry in flake_dir.iterdir():
        if not entry.is_file() or not entry.name.startswith(BACKUP_PREFIX):
            continue
        suffix = entry.name.removeprefix(BACKUP_PREFIX)
        parsed = _parse_backup_timestamp(suffix)
        if parsed is None:
            continue
        backups.append((parsed, entry))
    backups.sort(key=lambda item: (item[0], item[1].name))
    return backups


def _next_unique_backup_path(flake_dir: Path, now: datetime.datetime) -> Path:
    """Choose a unique UTC timestamp backup path so same-day runs never overwrite backups."""
    candidate_ts = now.astimezone(datetime.UTC).replace(microsecond=0)
    while True:
        candidate = flake_dir / f"{BACKUP_PREFIX}{candidate_ts.strftime(TIMESTAMP_FMT)}"
        if not candidate.exists():
            return candidate
        candidate_ts += datetime.timedelta(seconds=1)


def refresh_flake_lock(
    flake_dir: Path,
    *,
    nix_bin: str = "nix",
    now: datetime.datetime | None = None,
    max_backups: int = MAX_BACKUPS,
) -> Path:
    """Back up ``flake.lock``, prune old backups, update via ``nix``, and restore on any failure."""
    lock_path = flake_dir / LOCK_FILENAME
    if not lock_path.is_file():
        raise FileNotFoundError(f"flake.lock not found: {lock_path}")

    current_time = now if now is not None else datetime.datetime.now(tz=datetime.UTC)
    backup_path = _next_unique_backup_path(flake_dir, current_time)
    _copy_file_atomic(lock_path, backup_path)

    backups = list_dated_backups(flake_dir)
    excess = len(backups) - max_backups
    if excess > 0:
        for _, stale_path in backups[:excess]:
            stale_path.unlink()

    try:
        _ = subprocess.run(
            [nix_bin, "flake", "update", "--flake", str(flake_dir)],
            check=True,
        )
    except BaseException:
        _copy_file_atomic(backup_path, lock_path)
        raise

    return backup_path


def rollback_flake_lock(flake_dir: Path) -> Path | None:
    """Restore ``flake.lock`` from the newest valid backup, or return ``None`` if none exist."""
    backups = list_dated_backups(flake_dir)
    if not backups:
        return None
    _, latest_backup = backups[-1]
    _copy_file_atomic(latest_backup, flake_dir / LOCK_FILENAME)
    return latest_backup


class _CliArgs(argparse.Namespace):
    flake_dir: Path
    command: str


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Manage flake.lock backups and updates.")
    _ = parser.add_argument(
        "--flake-dir",
        type=Path,
        default=Path(os.environ.get("FLAKE_DIR", str(DEFAULT_FLAKE_DIR))),
        help="Flake directory containing flake.lock (default: $FLAKE_DIR or /nix/config).",
    )
    sub = parser.add_subparsers(dest="command", required=True)
    _ = sub.add_parser("refresh", help="Back up flake.lock, prune old backups, and update.")
    _ = sub.add_parser("rollback", help="Restore flake.lock from the newest backup.")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for ``flake-lock refresh`` and ``flake-lock rollback``."""
    _install_signal_handlers()
    args = _build_parser().parse_args(argv, namespace=_CliArgs())

    if args.command == "refresh":
        _ = refresh_flake_lock(args.flake_dir, nix_bin=os.environ.get("NIX_BIN", "nix"))
        return 0
    if args.command == "rollback":
        _ = rollback_flake_lock(args.flake_dir)
        return 0
    raise AssertionError(f"unexpected command: {args.command}")


if __name__ == "__main__":
    raise SystemExit(main())
