"""Host-free unit tests for scripts/deploy.py."""

from __future__ import annotations

import subprocess
from typing import TYPE_CHECKING

import pytest

from deploy import build_remote_ssh_command, build_rsync_command, deploy, main

if TYPE_CHECKING:
    from collections.abc import Sequence
    from pathlib import Path


def test_build_rsync_command_excludes_lock_and_caches(tmp_path: Path) -> None:
    cmd = build_rsync_command(
        tmp_path,
        remote_target="root@fv2.freopen.org",
        remote_dir="/nix/config",
    )
    assert cmd[0] == "rsync"
    assert "--exclude=flake.lock*" in cmd
    assert "--exclude=.git/" in cmd
    assert "--exclude=result" in cmd
    assert "--exclude=__pycache__/" in cmd
    assert "--delete" in cmd
    assert cmd[-2:] == [f"{tmp_path}/", "root@fv2.freopen.org:/nix/config"]


def test_build_remote_ssh_command_uses_single_session() -> None:
    cmd = build_remote_ssh_command(
        remote_target="root@fv2.freopen.org",
        remote_dir="/nix/config",
        action="boot",
    )
    assert cmd == [
        "ssh",
        "-t",
        "root@fv2.freopen.org",
        "nix run '/nix/config#deploy-remote' -- --flake /nix/config --action boot",
    ]


def test_deploy_runs_rsync_then_single_ssh(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    recorded: list[tuple[list[str], bool]] = []

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[bytes]:
        recorded.append((list(args), check))
        return subprocess.CompletedProcess(list(args), 0)

    rc = deploy(tmp_path, action="switch", runner=fake_runner, check_binaries=False)
    assert rc == 0
    assert len(recorded) == 2
    assert recorded[0][0][0] == "rsync"
    assert recorded[0][1] is True
    assert recorded[1][0][:3] == ["ssh", "-t", "root@fv2.freopen.org"]
    assert recorded[1][1] is False


def test_deploy_propagates_remote_abort_exit_code(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[bytes]:
        _ = check
        rc = 1 if args[0] == "ssh" else 0
        return subprocess.CompletedProcess(list(args), rc)

    assert deploy(tmp_path, action="boot", runner=fake_runner, check_binaries=False) == 1


def test_deploy_requires_flake_nix(tmp_path: Path) -> None:
    def unused_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[bytes]:
        _ = check
        return subprocess.CompletedProcess(list(args), 0)

    with pytest.raises(FileNotFoundError, match=r"flake\.nix"):
        _ = deploy(tmp_path, action="switch", runner=unused_runner, check_binaries=False)


def test_cli_rejects_unknown_flags() -> None:
    with pytest.raises(SystemExit) as exc_info:
        _ = main(["--booot"])
    assert exc_info.value.code == 2
