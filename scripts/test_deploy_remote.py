"""Host-free unit tests for scripts/deploy_remote.py."""

from __future__ import annotations

import subprocess
from pathlib import Path
from typing import TYPE_CHECKING

import pytest

from deploy_remote import PAGER_CMD, SYSTEM_PROFILE, SYSTEMD_RUN_PREFIX, main, run_remote_deploy

if TYPE_CHECKING:
    from collections.abc import Sequence


def _create_fake_closure(base_dir: Path, *, include_nixos_version: bool = True) -> Path:
    closure = base_dir / "fake-nixos-system"
    (closure / "bin").mkdir(parents=True, exist_ok=True)
    if include_nixos_version:
        _ = (closure / "nixos-version").write_text("26.11")
    _ = (closure / "bin" / "switch-to-configuration").write_text("#!/bin/sh\n")
    return closure


def test_remote_deploy_pages_diff_activates_exact_closure_and_cleans_up(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)
    calls: list[list[str]] = []
    seen_dirs: list[Path] = []
    paged_contents: list[bytes] = []
    tmp_existed_during_apply: list[bool] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        assert check is True
        argv = list(args)
        calls.append(argv)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            seen_dirs.append(cwd)
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff":
            assert capture_stdout is True
            return subprocess.CompletedProcess(argv, 0, stdout=b"\x1b[32m+new-pkg\x1b[0m\n")
        if argv[: len(PAGER_CMD)] == list(PAGER_CMD):
            paged_contents.append(Path(argv[-1]).read_bytes())
        if argv[0] in {"nix-env", "systemd-run"}:
            tmp_existed_during_apply.append(seen_dirs[0].exists())
        return subprocess.CompletedProcess(argv, 0)

    rc = run_remote_deploy(
        tmp_path,
        action="switch",
        runner=runner,
        prompt_fn=lambda _msg: "y",
        is_tty=True,
    )

    assert rc == 0
    assert len(seen_dirs) == 1
    assert tmp_existed_during_apply == [True, True]
    assert not seen_dirs[0].exists()
    assert paged_contents == [b"\x1b[32m+new-pkg\x1b[0m\n"]
    assert calls[0] == [
        "nixos-rebuild",
        "build",
        "--flake",
        str(tmp_path),
        "--no-update-lock-file",
    ]
    assert calls[1][0] == "nix-diff"
    assert calls[1][2] == str(closure)
    assert calls[2][: len(PAGER_CMD)] == list(PAGER_CMD)
    assert calls[3] == ["nix-env", "-p", str(SYSTEM_PROFILE), "--set", str(closure)]
    assert calls[4] == [
        *SYSTEMD_RUN_PREFIX,
        str(closure / "bin" / "switch-to-configuration"),
        "switch",
    ]


def test_remote_deploy_skips_pager_when_diff_empty(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)
    calls: list[list[str]] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (capture_stdout, check)
        argv = list(args)
        calls.append(argv)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff":
            return subprocess.CompletedProcess(argv, 0, stdout=b"   \n")
        return subprocess.CompletedProcess(argv, 0)

    rc = run_remote_deploy(
        tmp_path,
        action="switch",
        runner=runner,
        prompt_fn=lambda _msg: "n",
        is_tty=True,
    )

    assert rc == 1
    assert all(call[0] != "less" for call in calls)


def test_remote_deploy_writes_diff_directly_when_not_tty(
    tmp_path: Path,
    capfdbinary: pytest.CaptureFixture[bytes],
) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)
    calls: list[list[str]] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (capture_stdout, check)
        argv = list(args)
        calls.append(argv)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff":
            return subprocess.CompletedProcess(argv, 0, stdout=b"plain-diff\n")
        return subprocess.CompletedProcess(argv, 0)

    rc = run_remote_deploy(
        tmp_path,
        action="switch",
        runner=runner,
        prompt_fn=lambda _msg: "n",
        is_tty=False,
    )

    assert rc == 1
    assert all(call[0] != "less" for call in calls)
    assert b"plain-diff\n" in capfdbinary.readouterr().out


def test_remote_deploy_aborted_skips_apply_and_cleans_up(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)
    calls: list[list[str]] = []
    seen_dirs: list[Path] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (capture_stdout, check)
        argv = list(args)
        calls.append(argv)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            seen_dirs.append(cwd)
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff":
            return subprocess.CompletedProcess(argv, 0, stdout=b"diff\n")
        return subprocess.CompletedProcess(argv, 0)

    rc = run_remote_deploy(
        tmp_path,
        action="boot",
        runner=runner,
        prompt_fn=lambda _msg: "n",
        is_tty=True,
    )

    assert rc == 1
    assert len(calls) == 3
    assert not seen_dirs[0].exists()


def test_remote_deploy_fails_loudly_when_nix_diff_fails_and_cleans_up(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)
    seen_dirs: list[Path] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = capture_stdout
        argv = list(args)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            seen_dirs.append(cwd)
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff" and check:
            raise subprocess.CalledProcessError(returncode=1, cmd=argv)
        return subprocess.CompletedProcess(argv, 0)

    with pytest.raises(subprocess.CalledProcessError):
        _ = run_remote_deploy(
            tmp_path,
            action="switch",
            runner=runner,
            prompt_fn=lambda _msg: "y",
            is_tty=True,
        )

    assert len(seen_dirs) == 1
    assert not seen_dirs[0].exists()


def test_remote_deploy_refuses_to_activate_invalid_closure(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    bad_closure = _create_fake_closure(tmp_path, include_nixos_version=False)
    calls: list[list[str]] = []

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (capture_stdout, check)
        argv = list(args)
        calls.append(argv)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            (cwd / "result").symlink_to(bad_closure)
        if argv[0] == "nix-diff":
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        return subprocess.CompletedProcess(argv, 0)

    with pytest.raises(FileNotFoundError, match="nixos-version"):
        _ = run_remote_deploy(
            tmp_path,
            action="switch",
            runner=runner,
            prompt_fn=lambda _msg: "y",
            is_tty=True,
        )

    assert all(call[0] != "nix-env" for call in calls)


def test_remote_deploy_fails_if_result_missing(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (cwd, capture_stdout, check)
        return subprocess.CompletedProcess(list(args), 0)

    with pytest.raises(FileNotFoundError, match="did not produce"):
        _ = run_remote_deploy(tmp_path, action="switch", runner=runner)


def test_remote_deploy_eof_prompt_aborts_cleanly(tmp_path: Path) -> None:
    _ = (tmp_path / "flake.nix").write_text("{}")
    closure = _create_fake_closure(tmp_path)

    def runner(
        args: Sequence[str],
        *,
        cwd: Path | None = None,
        capture_stdout: bool = False,
        check: bool,
    ) -> subprocess.CompletedProcess[bytes]:
        _ = (capture_stdout, check)
        argv = list(args)
        if argv[:2] == ["nixos-rebuild", "build"] and cwd is not None:
            (cwd / "result").symlink_to(closure)
        if argv[0] == "nix-diff":
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        return subprocess.CompletedProcess(argv, 0)

    def eof_prompt(_msg: str) -> str:
        raise EOFError

    rc = run_remote_deploy(
        tmp_path,
        action="switch",
        runner=runner,
        prompt_fn=eof_prompt,
        is_tty=True,
    )
    assert rc == 1


def test_cli_rejects_invalid_action() -> None:
    with pytest.raises(SystemExit) as exc_info:
        _ = main(["--action", "invalid"])
    assert exc_info.value.code == 2
