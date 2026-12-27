"""Host-free unit tests and packaged-binary integration test for flake_lock."""

from __future__ import annotations

import datetime
import json
import os
import signal
import stat
import subprocess
import sys
from typing import TYPE_CHECKING

import pytest
from plumbum import ProcessExecutionError

from flake_lock import list_dated_backups, main, refresh_flake_lock, rollback_flake_lock

if TYPE_CHECKING:
    from pathlib import Path


def _write_fake_nix(tmp_path: Path, *, fail: bool, content: str = "updated-lock\n") -> Path:
    script = tmp_path / ("fake-nix-fail.py" if fail else "fake-nix-ok.py")
    body = (
        f"#!{sys.executable}\n"
        "from pathlib import Path\n"
        "import sys\n"
        "flake_dir = Path(sys.argv[sys.argv.index('--flake') + 1])\n"
        + (
            "(flake_dir / 'flake.lock').write_text('corrupted-new-lock\\n')\nsys.exit(1)\n"
            if fail
            else f"(flake_dir / 'flake.lock').write_text({content!r})\n"
        )
    )
    _ = script.write_text(body, encoding="utf-8")
    script.chmod(script.stat().st_mode | stat.S_IXUSR)
    return script


def test_list_dated_backups_supports_legacy_and_timestamps_and_ignores_invalid(
    tmp_path: Path,
) -> None:
    _ = (tmp_path / "flake.lock.bak.2026-01-03").write_text("legacy-newer")
    _ = (tmp_path / "flake.lock.bak.2026-01-01").write_text("legacy-older")
    _ = (tmp_path / "flake.lock.bak.2026-01-03T09-30-00Z").write_text("ts")
    _ = (tmp_path / "flake.lock.bak.abcd-ef-gh").write_text("ignored")
    _ = (tmp_path / "flake.lock.bak.2026-02-30").write_text("invalid-date")
    _ = (tmp_path / "flake.lock.bak.2026-1-1").write_text("short")
    (tmp_path / "flake.lock.bak.2026-01-02").mkdir()

    found = list_dated_backups(tmp_path)
    assert [p.name for _, p in found] == [
        "flake.lock.bak.2026-01-01",
        "flake.lock.bak.2026-01-03",
        "flake.lock.bak.2026-01-03T09-30-00Z",
    ]


def test_refresh_updates_lock_and_prunes_to_five(tmp_path: Path) -> None:
    for day in range(1, 7):
        _ = (tmp_path / f"flake.lock.bak.2020-01-0{day}").write_text(f"old-{day}\n")
    lock = tmp_path / "flake.lock"
    _ = lock.write_text("original-lock\n")
    lock.chmod(0o640)

    fake_nix = _write_fake_nix(tmp_path, fail=False)
    backup = refresh_flake_lock(
        tmp_path,
        nix_bin=str(fake_nix),
        now=datetime.datetime(2026, 12, 25, 9, 0, 0, tzinfo=datetime.UTC),
    )

    assert backup.name == "flake.lock.bak.2026-12-25T09-00-00Z"
    assert lock.read_text() == "updated-lock\n"
    remaining = [p.name for _, p in list_dated_backups(tmp_path)]
    assert remaining == [
        "flake.lock.bak.2020-01-03",
        "flake.lock.bak.2020-01-04",
        "flake.lock.bak.2020-01-05",
        "flake.lock.bak.2020-01-06",
        "flake.lock.bak.2026-12-25T09-00-00Z",
    ]
    assert backup.stat().st_mode & 0o777 == 0o640


def test_refresh_twice_same_day_preserves_both_backups(tmp_path: Path) -> None:
    lock = tmp_path / "flake.lock"
    _ = lock.write_text("v0\n")
    ts = datetime.datetime(2026, 12, 25, 9, 0, 0, tzinfo=datetime.UTC)

    first_backup = refresh_flake_lock(
        tmp_path,
        nix_bin=str(_write_fake_nix(tmp_path, fail=False, content="v1\n")),
        now=ts,
    )
    second_backup = refresh_flake_lock(
        tmp_path,
        nix_bin=str(_write_fake_nix(tmp_path, fail=False, content="v2\n")),
        now=ts,
    )

    assert first_backup != second_backup
    assert first_backup.read_text() == "v0\n"
    assert second_backup.read_text() == "v1\n"
    assert lock.read_text() == "v2\n"


def test_refresh_restores_lock_on_nix_failure(tmp_path: Path) -> None:
    lock = tmp_path / "flake.lock"
    _ = lock.write_text("pre-failure-lock\n")
    fake_nix = _write_fake_nix(tmp_path, fail=True)

    with pytest.raises(ProcessExecutionError):
        _ = refresh_flake_lock(
            tmp_path,
            nix_bin=str(fake_nix),
            now=datetime.datetime(2026, 12, 25, 9, 0, 0, tzinfo=datetime.UTC),
        )

    assert lock.read_text() == "pre-failure-lock\n"


def test_refresh_restores_lock_on_sigterm_system_exit(tmp_path: Path) -> None:
    lock = tmp_path / "flake.lock"
    _ = lock.write_text("pre-term-lock\n")
    fake_nix = tmp_path / "fake-nix-sigterm.py"
    _ = fake_nix.write_text(
        f"#!{sys.executable}\n"
        "from pathlib import Path\n"
        "import os, signal, sys, time\n"
        "flake_dir = Path(sys.argv[sys.argv.index('--flake') + 1])\n"
        "(flake_dir / 'flake.lock').write_text('partial-write\\n')\n"
        "os.kill(os.getppid(), signal.SIGTERM)\n"
        "time.sleep(5)\n",
        encoding="utf-8",
    )
    fake_nix.chmod(fake_nix.stat().st_mode | stat.S_IXUSR)

    settings_file = tmp_path / "settings.json"
    _ = settings_file.write_text(json.dumps({"flake_dir": str(tmp_path)}), encoding="utf-8")

    prev_sighup = signal.getsignal(signal.SIGHUP)
    prev_sigterm = signal.getsignal(signal.SIGTERM)
    try:
        with pytest.raises(SystemExit) as exc_info:
            _ = main(["refresh", "--settings", str(settings_file), "--nix-bin", str(fake_nix)])
    finally:
        _ = signal.signal(signal.SIGHUP, prev_sighup)
        _ = signal.signal(signal.SIGTERM, prev_sigterm)

    assert exc_info.value.code == 128 + signal.SIGTERM
    assert lock.read_text() == "pre-term-lock\n"


def test_refresh_missing_lock_raises(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError):
        _ = refresh_flake_lock(tmp_path)


def test_rollback_restores_newest_backup(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.lock.bak.2026-01-01").write_text("older\n")
    _ = (tmp_path / "flake.lock.bak.2026-02-01T12-00-00Z").write_text("newer\n")
    lock = tmp_path / "flake.lock"
    _ = lock.write_text("broken\n")

    restored = rollback_flake_lock(tmp_path)
    assert restored == tmp_path / "flake.lock.bak.2026-02-01T12-00-00Z"
    assert lock.read_text() == "newer\n"


def test_rollback_with_no_backups_is_noop(tmp_path: Path) -> None:
    assert rollback_flake_lock(tmp_path) is None


def test_cli_main_refresh_and_rollback(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.lock").write_text("initial\n")
    fake_nix = _write_fake_nix(tmp_path, fail=False)
    settings_file = tmp_path / "settings.json"
    _ = settings_file.write_text(json.dumps({"flake_dir": str(tmp_path)}), encoding="utf-8")

    assert main(["refresh", "--settings", str(settings_file), "--nix-bin", str(fake_nix)]) == 0
    assert (tmp_path / "flake.lock").read_text() == "updated-lock\n"

    _ = (tmp_path / "flake.lock").write_text("bad-upgrade\n")
    assert main(["rollback", "--settings", str(settings_file)]) == 0
    assert (tmp_path / "flake.lock").read_text() == "initial\n"


@pytest.mark.integration
def test_packaged_binary_end_to_end(tmp_path: Path) -> None:
    """Exercise the wrapped flake-lock binary inside NixOS system.checks."""
    binary = os.environ["FLAKE_LOCK_BIN"]

    _ = (tmp_path / "flake.lock").write_text("initial\n")
    fake_nix = _write_fake_nix(tmp_path, fail=False)
    settings_file = tmp_path / "settings.json"
    _ = settings_file.write_text(json.dumps({"flake_dir": str(tmp_path)}), encoding="utf-8")
    env = {**os.environ, "FLAKE_LOCK_SETTINGS": str(settings_file)}

    _ = subprocess.run([binary, "refresh", "--nix-bin", str(fake_nix)], env=env, check=True)
    assert (tmp_path / "flake.lock").read_text() == "updated-lock\n"

    _ = (tmp_path / "flake.lock").write_text("bad\n")
    _ = subprocess.run([binary, "rollback"], env=env, check=True)
    assert (tmp_path / "flake.lock").read_text() == "initial\n"
