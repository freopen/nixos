"""Host-free unit tests for scripts/deploy.py exercising real Plumbum LocalMachine commands."""

from __future__ import annotations

import contextlib
import json
import os
import stat
import sys
from pathlib import Path
from typing import TYPE_CHECKING, cast

import pytest
from plumbum import ProcessExecutionError, local

from deploy import (
    SYSTEM_PROFILE,
    SYSTEMD_RUN_PREFIX,
    build_rsync_args,
    deploy,
    deploy_on_remote,
    main,
)

if TYPE_CHECKING:
    from collections.abc import Generator


def _write_fake_bin(bin_dir: Path, name: str, body: str) -> Path:
    script = bin_dir / name
    _ = script.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
    script.chmod(script.stat().st_mode | stat.S_IXUSR)
    return script


def _create_fake_closure(base_dir: Path, *, include_nixos_version: bool = True) -> Path:
    closure = base_dir / "fake-nixos-system"
    (closure / "bin").mkdir(parents=True, exist_ok=True)
    if include_nixos_version:
        _ = (closure / "nixos-version").write_text("26.11", encoding="utf-8")
    _ = (closure / "bin" / "switch-to-configuration").write_text("#!/bin/sh\n", encoding="utf-8")
    return closure


@contextlib.contextmanager
def _fake_deploy_toolchain(
    tmp_path: Path,
    *,
    closure: Path | None = None,
    produce_result: bool = True,
    diff_output: str = "\x1b[32m+new-pkg\x1b[0m\n",
    fail_nix_diff: bool = False,
) -> Generator[tuple[Path, Path]]:
    """Prepend fake deploy binaries onto Plumbum's PATH and return (log_path, paged_path)."""
    bin_dir = tmp_path / "fake-bin"
    bin_dir.mkdir(exist_ok=True)
    log_path = tmp_path / "calls.jsonl"
    paged_path = tmp_path / "paged.txt"
    built = closure if closure is not None else _create_fake_closure(tmp_path)

    log_snippet = (
        "import json, os, pathlib, sys\n"
        f"log_path = {str(log_path)!r}\n"
        "def record(name):\n"
        "    entry = {'cmd': [name, *sys.argv[1:]], 'cwd': os.getcwd()}\n"
        "    with open(log_path, 'a', encoding='utf-8') as f:\n"
        "        f.write(json.dumps(entry) + '\\n')\n"
    )

    _ = _write_fake_bin(
        bin_dir,
        "nixos-rebuild",
        log_snippet
        + "record('nixos-rebuild')\n"
        + (f"pathlib.Path('result').symlink_to({str(built)!r})\n" if produce_result else ""),
    )
    _ = _write_fake_bin(
        bin_dir,
        "nix-diff",
        log_snippet
        + "record('nix-diff')\n"
        + ("sys.exit(1)\n" if fail_nix_diff else f"sys.stdout.write({diff_output!r})\n"),
    )
    _ = _write_fake_bin(
        bin_dir,
        "less",
        log_snippet + "record('less')\n" + f"pathlib.Path({str(paged_path)!r}).write_text("
        "pathlib.Path(sys.argv[-1]).read_text(encoding='utf-8'), encoding='utf-8')\n",
    )
    for tool in ("rsync", "nix-env", "systemd-run"):
        _ = _write_fake_bin(bin_dir, tool, log_snippet + f"record({tool!r})\n")

    # Provide readlink in case the Nix sandbox doesn't have coreutils readlink on PATH.
    _ = _write_fake_bin(
        bin_dir,
        "readlink",
        "import pathlib, sys\nprint(pathlib.Path(sys.argv[-1]).resolve())\n",
    )

    with local.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '')}"):
        local.clear_program_cache()
        try:
            yield log_path, paged_path
        finally:
            local.clear_program_cache()


def _read_calls(log_path: Path) -> list[dict[str, object]]:
    if not log_path.exists():
        return []
    return [
        cast("dict[str, object]", json.loads(line))  # pyright: ignore[reportAny]
        for line in log_path.read_text(encoding="utf-8").splitlines()
    ]


def test_build_rsync_args_excludes_lock_and_caches(tmp_path: Path) -> None:
    args = build_rsync_args(
        tmp_path,
        remote_target="root@fv2.freopen.org",
        remote_dir="/nix/config",
        ssh_opts=["-o", "ControlPath=/run/s"],
    )
    assert "--exclude=flake.lock*" in args
    assert "--exclude=.git/" in args
    assert "--exclude=result" in args
    assert "--exclude=__pycache__/" in args
    assert "--delete" in args
    assert "-e" in args
    assert args[args.index("-e") + 1] == "ssh -o ControlPath=/run/s"
    assert args[-2:] == [f"{tmp_path}/", "root@fv2.freopen.org:/nix/config"]


def test_deploy_syncs_pages_diff_locally_activates_and_cleans_up(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    repo.mkdir()
    _ = (repo / "flake.nix").write_text("{}", encoding="utf-8")
    closure = _create_fake_closure(tmp_path)

    with _fake_deploy_toolchain(tmp_path, closure=closure) as (log_path, paged_path):
        rc = deploy(
            repo,
            action="switch",
            remote=local,
            prompt_fn=lambda _msg: "y",
            is_tty=True,
            check_binaries=False,
        )

    assert rc == 0
    assert paged_path.read_text(encoding="utf-8") == "\x1b[32m+new-pkg\x1b[0m\n"
    entries = _read_calls(log_path)
    cmds = [cast("list[str]", e["cmd"]) for e in entries]
    build_cwd = Path(cast("str", entries[1]["cwd"]))
    assert not build_cwd.exists()
    assert cmds[0][0] == "rsync"
    assert cmds[1] == [
        "nixos-rebuild",
        "build",
        "--flake",
        "/nix/config",
        "--no-update-lock-file",
    ]
    assert cmds[2] == [
        "nix-diff",
        "/run/current-system",
        str(closure.resolve()),
        "--color",
        "always",
        "--skip-already-compared",
        "--context",
        "3",
    ]
    assert cmds[3][:2] == ["less", "-FRX"]
    assert cmds[4] == ["nix-env", "-p", SYSTEM_PROFILE, "--set", str(closure.resolve())]
    assert cmds[5] == [
        *SYSTEMD_RUN_PREFIX,
        str(closure.resolve() / "bin" / "switch-to-configuration"),
        "switch",
    ]


def test_deploy_on_remote_skips_pager_when_diff_empty(tmp_path: Path) -> None:
    with _fake_deploy_toolchain(tmp_path, diff_output="   \n") as (log_path, _):
        rc = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="switch",
            prompt_fn=lambda _msg: "n",
            is_tty=True,
        )

    assert rc == 1
    cmds = [cast("list[str]", e["cmd"]) for e in _read_calls(log_path)]
    assert all(cmd[0] != "less" for cmd in cmds)


def test_deploy_on_remote_writes_diff_directly_when_not_tty(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    with _fake_deploy_toolchain(tmp_path, diff_output="plain-diff\n") as (log_path, _):
        rc = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="switch",
            prompt_fn=lambda _msg: "n",
            is_tty=False,
        )

    assert rc == 1
    cmds = [cast("list[str]", e["cmd"]) for e in _read_calls(log_path)]
    assert all(cmd[0] != "less" for cmd in cmds)
    assert "plain-diff\n" in capsys.readouterr().out


def test_deploy_on_remote_aborted_skips_apply_and_cleans_up(tmp_path: Path) -> None:
    with _fake_deploy_toolchain(tmp_path, diff_output="diff\n") as (log_path, _):
        rc = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="boot",
            prompt_fn=lambda _msg: "n",
            is_tty=True,
        )

    assert rc == 1
    entries = _read_calls(log_path)
    assert [cast("list[str]", e["cmd"])[0] for e in entries] == [
        "nixos-rebuild",
        "nix-diff",
        "less",
    ]
    assert not Path(cast("str", entries[0]["cwd"])).exists()


def test_deploy_on_remote_cleans_up_when_nix_diff_fails(tmp_path: Path) -> None:
    with (
        _fake_deploy_toolchain(tmp_path, fail_nix_diff=True) as (log_path, _),
        pytest.raises(ProcessExecutionError),
    ):
        _ = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="switch",
            prompt_fn=lambda _msg: "y",
            is_tty=True,
        )

    entries = _read_calls(log_path)
    assert not Path(cast("str", entries[0]["cwd"])).exists()


def test_deploy_on_remote_refuses_to_activate_invalid_closure(tmp_path: Path) -> None:
    bad_closure = _create_fake_closure(tmp_path, include_nixos_version=False)
    with (
        _fake_deploy_toolchain(tmp_path, closure=bad_closure, diff_output="") as (log_path, _),
        pytest.raises(FileNotFoundError, match="nixos-version"),
    ):
        _ = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="switch",
            prompt_fn=lambda _msg: "y",
            is_tty=True,
        )

    entries = _read_calls(log_path)
    assert all(cast("list[str]", e["cmd"])[0] != "nix-env" for e in entries)
    assert not Path(cast("str", entries[0]["cwd"])).exists()


def test_deploy_on_remote_fails_if_result_missing(tmp_path: Path) -> None:
    with (
        _fake_deploy_toolchain(tmp_path, produce_result=False) as (log_path, _),
        pytest.raises(FileNotFoundError, match="did not produce"),
    ):
        _ = deploy_on_remote(local, flake_dir="/nix/config", action="switch")

    entries = _read_calls(log_path)
    assert not Path(cast("str", entries[0]["cwd"])).exists()


def test_deploy_on_remote_eof_prompt_aborts_cleanly(tmp_path: Path) -> None:
    def eof_prompt(_msg: str) -> str:
        raise EOFError

    with _fake_deploy_toolchain(tmp_path, diff_output="") as (log_path, _):
        rc = deploy_on_remote(
            local,
            flake_dir="/nix/config",
            action="switch",
            prompt_fn=eof_prompt,
            is_tty=True,
        )

    assert rc == 1
    entries = _read_calls(log_path)
    assert not Path(cast("str", entries[0]["cwd"])).exists()


def test_deploy_requires_flake_nix(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError, match=r"flake\.nix"):
        _ = deploy(tmp_path, action="switch", remote=local, check_binaries=False)


def test_cli_rejects_unknown_flags() -> None:
    with pytest.raises(SystemExit) as exc_info:
        _ = main(["--booot"])
    assert exc_info.value.code != 0
