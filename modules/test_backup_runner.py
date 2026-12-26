"""Unit tests and sandboxed restic + rclone integration test for backup_runner."""

from __future__ import annotations

import gzip
import json
import os
import pwd
import sqlite3
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, NoReturn, cast

import pytest

import backup_runner
from backup_runner import (
    RESTIC_ERR_NO_REPOSITORY,
    BackupConfig,
    BackupConfigError,
    acquire_runner_lock,
    clean_staging_dirs,
    exec_restic,
    load_config,
    main,
    run_backup,
    run_maintain,
)

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence


def _make_config(
    tmp_path: Path,
    *,
    destinations: Mapping[str, str] | None = None,
    initialize: bool = True,
    staging_dirs: tuple[Path, ...] = (),
    exclude_file: Path | None = None,
    prune_opts: tuple[str, ...] = ("--keep-daily", "7"),
    check_data_subset: str | None = "1%",
) -> BackupConfig:
    pw = tmp_path / "password"
    _ = pw.write_text("test-password\n", encoding="utf-8")
    rclone_conf = tmp_path / "rclone.conf"
    _ = rclone_conf.write_text("", encoding="utf-8")
    files_from = tmp_path / "paths"
    _ = files_from.write_text(f"{tmp_path / 'data'}\n", encoding="utf-8")
    return BackupConfig(
        password_file=pw,
        rclone_config_file=rclone_conf,
        cache_dir=tmp_path / "cache",
        files_from=files_from,
        exclude_file=exclude_file,
        staging_dirs=staging_dirs,
        destinations=destinations
        if destinations is not None
        else {"b2": "rclone:b2-repo:", "r2": "rclone:r2-repo:"},
        initialize=initialize,
        extra_backup_args=(),
        prune_opts=prune_opts,
        check_data_subset=check_data_subset,
    )


def test_load_config_valid_and_invalid(tmp_path: Path) -> None:
    cfg_path = tmp_path / "config.json"
    _ = cfg_path.write_text(
        json.dumps(
            {
                "password_file": "/run/agenix/pw",
                "rclone_config_file": "/run/agenix/rclone",
                "cache_dir": "/var/cache/backup",
                "files_from": "/nix/store/paths",
                "exclude_file": None,
                "staging_dirs": ["/var/lib/backup-staging/immich-db"],
                "destinations": {"r2": "rclone:r2-repo:"},
                "initialize": True,
                "extra_backup_args": ["--verbose"],
                "prune_opts": ["--keep-daily", "7"],
                "check_data_subset": "1%",
            }
        ),
        encoding="utf-8",
    )
    loaded = load_config(cfg_path)
    assert loaded.password_file == Path("/run/agenix/pw")
    assert loaded.rclone_config_file == Path("/run/agenix/rclone")
    assert loaded.staging_dirs == (Path("/var/lib/backup-staging/immich-db"),)
    assert loaded.destinations == {"r2": "rclone:r2-repo:"}
    assert loaded.extra_backup_args == ("--verbose",)

    bad_path = tmp_path / "bad.json"
    _ = bad_path.write_text(json.dumps({"destinations": {}}), encoding="utf-8")
    with pytest.raises(BackupConfigError, match="at least one backup destination"):
        _ = load_config(bad_path)


def test_backup_auto_initializes_and_cleans_staging(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    staging = tmp_path / "staging" / "immich-db"
    staging.mkdir(parents=True)
    _ = (staging / "immich-db.sql").write_text("SELECT 1;\n", encoding="utf-8")
    nested = staging / "subdir"
    nested.mkdir()
    _ = (nested / "nested.txt").write_text("x", encoding="utf-8")
    excludes = tmp_path / "excludes"
    _ = excludes.write_text("*.tmp\n", encoding="utf-8")

    cfg = _make_config(tmp_path, staging_dirs=(staging,), exclude_file=excludes)
    calls: list[tuple[list[str], str, str]] = []

    def fake_run(
        argv: Sequence[str],
        *,
        env: Mapping[str, str],
        capture_output: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        _ = capture_output
        cmd = list(argv)
        calls.append((cmd, env["RESTIC_REPOSITORY"], env["RESTIC_CACHE_DIR"]))
        if cmd[1:3] == ["cat", "config"] and env["RESTIC_REPOSITORY"] == "rclone:b2-repo:":
            return subprocess.CompletedProcess(cmd, RESTIC_ERR_NO_REPOSITORY, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(backup_runner, "_run_cmd", fake_run)
    rc = run_backup(cfg, base_env={})

    assert rc == 0
    assert [c[0][1] for c in calls] == ["cat", "init", "backup", "cat", "backup"]
    b2_backup_cmd = calls[2][0]
    assert "--group-by" in b2_backup_cmd
    assert "host" in b2_backup_cmd
    assert f"--files-from-verbatim={cfg.files_from}" in b2_backup_cmd
    assert f"--exclude-file={excludes}" in b2_backup_cmd
    # Staging directory itself is preserved with empty contents.
    assert staging.is_dir()
    assert list(staging.iterdir()) == []


def test_backup_isolates_cat_config_and_partial_read_failures(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    staging = tmp_path / "staging"
    staging.mkdir()
    _ = (staging / "dump.sql").write_text("data", encoding="utf-8")
    cfg = _make_config(
        tmp_path,
        destinations={
            "a_auth_err": "rclone:a:",
            "b_partial": "rclone:b:",
            "c_ok": "rclone:c:",
        },
        staging_dirs=(staging,),
    )
    seen: list[tuple[str, str]] = []

    def fake_run(
        argv: Sequence[str],
        *,
        env: Mapping[str, str],
        capture_output: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        _ = capture_output
        repo = env["RESTIC_REPOSITORY"]
        subcmd = argv[1]
        seen.append((repo, subcmd))
        if repo == "rclone:a:" and subcmd == "cat":
            return subprocess.CompletedProcess(list(argv), 12, "", "wrong password")
        if repo == "rclone:b:" and subcmd == "backup":
            return subprocess.CompletedProcess(list(argv), 3, "", "incomplete read")
        return subprocess.CompletedProcess(list(argv), 0, "", "")

    monkeypatch.setattr(backup_runner, "_run_cmd", fake_run)
    rc = run_backup(cfg, base_env={})

    assert rc == 1
    assert seen == [
        ("rclone:a:", "cat"),
        ("rclone:b:", "cat"),
        ("rclone:b:", "backup"),
        ("rclone:c:", "cat"),
        ("rclone:c:", "backup"),
    ]
    assert list(staging.iterdir()) == []


def test_maintain_runs_sequence_with_fault_isolation(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    cfg = _make_config(tmp_path)
    seen: list[tuple[str, list[str]]] = []

    def fake_run(
        argv: Sequence[str],
        *,
        env: Mapping[str, str],
        capture_output: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        _ = capture_output
        cmd = list(argv)
        repo = env["RESTIC_REPOSITORY"]
        seen.append((repo, cmd))
        if repo == "rclone:b2-repo:" and cmd[1] == "forget":
            return subprocess.CompletedProcess(cmd, 1, "", "prune failed")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(backup_runner, "_run_cmd", fake_run)
    rc = run_maintain(cfg, base_env={})

    assert rc == 1
    assert [(r, c[1]) for r, c in seen] == [
        ("rclone:b2-repo:", "unlock"),
        ("rclone:b2-repo:", "forget"),
        ("rclone:r2-repo:", "unlock"),
        ("rclone:r2-repo:", "forget"),
        ("rclone:r2-repo:", "check"),
    ]
    r2_forget = seen[3][1]
    assert r2_forget == [
        "restic",
        "forget",
        "--group-by",
        "host",
        "--prune",
        "--keep-daily",
        "7",
    ]
    r2_check = seen[4][1]
    assert r2_check == ["restic", "check", "--with-cache", "--read-data-subset=1%"]


def test_main_destination_filter_and_unknown_destination(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    cfg_path = tmp_path / "cfg.json"
    _ = cfg_path.write_text(
        json.dumps(
            {
                "password_file": str(tmp_path / "pw"),
                "rclone_config_file": None,
                "cache_dir": str(tmp_path / "cache"),
                "files_from": str(tmp_path / "paths"),
                "exclude_file": None,
                "staging_dirs": [],
                "destinations": {"b2": "rclone:b2-repo:", "r2": "rclone:r2-repo:"},
                "initialize": False,
                "extra_backup_args": [],
                "prune_opts": [],
                "check_data_subset": None,
            }
        ),
        encoding="utf-8",
    )
    repos_run: list[str] = []

    def fake_run(
        argv: Sequence[str],
        *,
        env: Mapping[str, str],
        capture_output: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        _ = capture_output
        repos_run.append(env["RESTIC_REPOSITORY"])
        return subprocess.CompletedProcess(list(argv), 0, "", "")

    monkeypatch.setattr(backup_runner, "_run_cmd", fake_run)
    assert main(["--config", str(cfg_path), "backup", "--destination", "r2"]) == 0
    assert repos_run == ["rclone:r2-repo:"]

    assert main(["--config", str(cfg_path), "backup", "--destination", "missing"]) == 1
    assert "Unknown destination 'missing'" in capsys.readouterr().err


def test_runner_lock_contention(tmp_path: Path) -> None:
    cache_dir = tmp_path / "cache"
    with (
        acquire_runner_lock(cache_dir),
        pytest.raises(BlockingIOError),
        acquire_runner_lock(cache_dir, non_blocking=True),
    ):
        pass


def test_clean_staging_dirs_ignores_missing(tmp_path: Path) -> None:
    assert clean_staging_dirs([tmp_path / "does-not-exist"]) == []


class _ExecIntercepted(BaseException):
    """Sentinel raised by mocked os.execvpe to inspect arguments without replacing the process."""

    def __init__(self, binary: str, argv: list[str], env: dict[str, str]) -> None:
        super().__init__(binary)
        self.binary = binary
        self.argv = argv
        self.env = env


def test_exec_subcommand_forwards_args_including_help(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    cfg_path = tmp_path / "cfg.json"
    _ = cfg_path.write_text(
        json.dumps(
            {
                "password_file": str(tmp_path / "pw"),
                "rclone_config_file": str(tmp_path / "rclone.conf"),
                "cache_dir": str(tmp_path / "cache"),
                "files_from": str(tmp_path / "paths"),
                "exclude_file": None,
                "staging_dirs": [],
                "destinations": {"r2": "rclone:r2-repo:"},
                "initialize": True,
                "extra_backup_args": [],
                "prune_opts": [],
                "check_data_subset": None,
                "user": "backup",
            }
        ),
        encoding="utf-8",
    )

    def fake_execvpe(binary: str, argv: Sequence[str], env: Mapping[str, str]) -> NoReturn:
        raise _ExecIntercepted(binary, list(argv), dict(env))

    monkeypatch.setattr(os, "geteuid", lambda: 1000)
    monkeypatch.setattr(os, "execvpe", fake_execvpe)

    with pytest.raises(_ExecIntercepted) as exc_info:
        _ = main(["--config", str(cfg_path), "exec", "r2", "--", "--help"])

    caught = exc_info.value
    assert caught.binary == "restic"
    assert caught.argv == ["restic", "--help"]
    assert caught.env["RESTIC_REPOSITORY"] == "rclone:r2-repo:"
    assert caught.env["RESTIC_PASSWORD_FILE"] == str(tmp_path / "pw")
    assert caught.env["RESTIC_CACHE_DIR"] == str(tmp_path / "cache" / "r2")
    assert caught.env["RCLONE_CONFIG"] == str(tmp_path / "rclone.conf")


def test_exec_restic_drops_privileges_when_root(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    cfg = BackupConfig(
        password_file=tmp_path / "pw",
        rclone_config_file=tmp_path / "rclone.conf",
        cache_dir=tmp_path / "cache",
        files_from=tmp_path / "paths",
        exclude_file=None,
        staging_dirs=(),
        destinations={"r2": "rclone:r2-repo:"},
        initialize=True,
        extra_backup_args=(),
        prune_opts=(),
        check_data_subset=None,
        user="backup",
    )
    events: list[tuple[str, object]] = []
    fake_pw = pwd.struct_passwd(("backup", "x", 999, 998, "", "/var/cache/backup", "/sbin/nologin"))

    def fake_getpwnam(name: str) -> pwd.struct_passwd:
        assert name == "backup"
        return fake_pw

    def fake_initgroups(name: str, gid: int) -> None:
        events.append(("initgroups", (name, gid)))

    def fake_setgid(gid: int) -> None:
        events.append(("setgid", gid))

    def fake_setuid(uid: int) -> None:
        events.append(("setuid", uid))

    def fake_execvpe(binary: str, argv: Sequence[str], env: Mapping[str, str]) -> NoReturn:
        events.append(("execvpe", list(argv)))
        raise _ExecIntercepted(binary, list(argv), dict(env))

    monkeypatch.setattr(os, "geteuid", lambda: 0)
    monkeypatch.setattr(pwd, "getpwnam", fake_getpwnam)
    monkeypatch.setattr(os, "initgroups", fake_initgroups)
    monkeypatch.setattr(os, "setgid", fake_setgid)
    monkeypatch.setattr(os, "setuid", fake_setuid)
    monkeypatch.setattr(os, "execvpe", fake_execvpe)

    with pytest.raises(_ExecIntercepted) as exc_info:
        exec_restic(cfg, "r2", ["snapshots", "--json"], base_env={"HOME": "/root"})

    assert events == [
        ("initgroups", ("backup", 998)),
        ("setgid", 998),
        ("setuid", 999),
        ("execvpe", ["restic", "snapshots", "--json"]),
    ]
    assert exc_info.value.env["HOME"] == "/var/cache/backup"
    assert exc_info.value.env["USER"] == "backup"
    assert exc_info.value.env["LOGNAME"] == "backup"


def test_exec_unknown_destination_returns_error(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    cfg_path = tmp_path / "cfg.json"
    _ = cfg_path.write_text(
        json.dumps(
            {
                "password_file": str(tmp_path / "pw"),
                "rclone_config_file": None,
                "cache_dir": str(tmp_path / "cache"),
                "files_from": str(tmp_path / "paths"),
                "exclude_file": None,
                "staging_dirs": [],
                "destinations": {"r2": "rclone:r2-repo:"},
                "initialize": False,
                "extra_backup_args": [],
                "prune_opts": [],
                "check_data_subset": None,
            }
        ),
        encoding="utf-8",
    )
    assert main(["--config", str(cfg_path), "exec", "missing", "--", "snapshots"]) == 1
    assert "Unknown destination 'missing'" in capsys.readouterr().err


def _snapshot_count(
    repo: str,
    *,
    password_file: Path,
    rclone_conf: Path,
    cache_dir: Path,
) -> int:
    env = {
        **os.environ,
        "RESTIC_REPOSITORY": repo,
        "RESTIC_PASSWORD_FILE": str(password_file),
        "RESTIC_CACHE_DIR": str(cache_dir),
        "RCLONE_CONFIG": str(rclone_conf),
    }
    res = subprocess.run(
        ["restic", "snapshots", "--json"],
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    parsed = cast("object", json.loads(res.stdout))  # pyright: ignore[reportAny]
    assert isinstance(parsed, list)
    return len(cast("Sequence[object]", parsed))


@dataclass(frozen=True, slots=True)
class _E2EWorkspace:
    root: Path
    password_file: Path
    rclone_conf: Path
    cache_dir: Path
    cfg_path: Path
    files_from: Path
    exclude_file: Path
    ghost_db: Path
    ghost_bak: Path
    fishnet_stats: Path
    immich_dump_path: Path
    immich_dump_name: str
    immich_sql_text: str
    staging_dir: Path

    def stage_immich(self) -> None:
        decompressed = subprocess.run(
            ["gzip", "-dc", "--", str(self.immich_dump_path)],
            check=True,
            capture_output=True,
        ).stdout
        _ = (self.staging_dir / "immich-db.sql").write_bytes(decompressed)
        _ = (self.staging_dir / "immich-db.source").write_text(
            f"{self.immich_dump_name}\n",
            encoding="utf-8",
        )

    def write_cfg(self, destinations: dict[str, str], prune_opts: list[str]) -> None:
        _ = self.cfg_path.write_text(
            json.dumps(
                {
                    "password_file": str(self.password_file),
                    "rclone_config_file": str(self.rclone_conf),
                    "cache_dir": str(self.cache_dir),
                    "files_from": str(self.files_from),
                    "exclude_file": str(self.exclude_file),
                    "staging_dirs": [str(self.staging_dir)],
                    "destinations": destinations,
                    "initialize": True,
                    "extra_backup_args": [],
                    "prune_opts": prune_opts,
                    "check_data_subset": "100%",
                }
            ),
            encoding="utf-8",
        )


def _init_e2e_workspace(root: Path) -> _E2EWorkspace:
    r2_bucket = root / "r2-bucket"
    b2_bucket = root / "b2-bucket"
    r2_bucket.mkdir()
    b2_bucket.mkdir()

    password_file = root / "password"
    _ = password_file.write_text("correct-horse-battery-staple\n", encoding="utf-8")

    rclone_conf = root / "rclone.conf"
    _ = rclone_conf.write_text(
        f"[localraw]\ntype = local\n\n"
        f"[r2-repo]\ntype = alias\nremote = localraw:{r2_bucket}\n\n"
        f"[b2-repo]\ntype = alias\nremote = localraw:{b2_bucket}\n",
        encoding="utf-8",
    )

    ghost_data = root / "ghost" / "data"
    ghost_data.mkdir(parents=True)
    ghost_db = ghost_data / "ghost.db"
    with sqlite3.connect(ghost_db) as conn:
        _ = conn.execute("CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT)")
        _ = conn.execute("INSERT INTO posts VALUES (1, 'hello backup')")
        conn.commit()
    ghost_bak = ghost_data / "ghost.db.bak"
    _ = subprocess.run(["sqlite3", str(ghost_db), f".backup {ghost_bak}"], check=True)

    fishnet_stats = root / "fishnet" / ".fishnet-stats"
    fishnet_stats.parent.mkdir(parents=True)
    _ = fishnet_stats.write_text('{"batches": 42}\n', encoding="utf-8")

    immich_backups = root / "immich-backups"
    immich_backups.mkdir()
    immich_dump_name = "immich-db-backup-20261226T020000-v3.4.3-pg15.sql.gz"
    immich_sql_text = (
        "-- immich dump\nCREATE TABLE assets (id int);\nINSERT INTO assets VALUES (1);\n"
    )
    immich_dump_path = immich_backups / immich_dump_name
    with gzip.open(immich_dump_path, "wb") as gz_file:
        _ = gz_file.write(immich_sql_text.encode("utf-8"))

    staging_dir = root / "staging" / "immich-db"
    staging_dir.mkdir(parents=True)

    files_from = root / "paths.txt"
    _ = files_from.write_text(
        "\n".join([str(root / "ghost"), str(fishnet_stats), str(staging_dir)]) + "\n",
        encoding="utf-8",
    )
    exclude_file = root / "excludes.txt"
    _ = exclude_file.write_text(
        "\n".join([str(ghost_db), f"{ghost_db}-shm", f"{ghost_db}-wal"]) + "\n",
        encoding="utf-8",
    )

    return _E2EWorkspace(
        root=root,
        password_file=password_file,
        rclone_conf=rclone_conf,
        cache_dir=root / "cache",
        cfg_path=root / "config.json",
        files_from=files_from,
        exclude_file=exclude_file,
        ghost_db=ghost_db,
        ghost_bak=ghost_bak,
        fishnet_stats=fishnet_stats,
        immich_dump_path=immich_dump_path,
        immich_dump_name=immich_dump_name,
        immich_sql_text=immich_sql_text,
        staging_dir=staging_dir,
    )


def _verify_restore(ws: _E2EWorkspace, dest_name: str, repo: str) -> None:
    restore_dir = ws.root / f"restore-{dest_name}"
    env = {
        **os.environ,
        "RESTIC_REPOSITORY": repo,
        "RESTIC_PASSWORD_FILE": str(ws.password_file),
        "RESTIC_CACHE_DIR": str(ws.cache_dir / dest_name),
        "RCLONE_CONFIG": str(ws.rclone_conf),
    }
    _ = subprocess.run(
        ["restic", "restore", "latest", "--target", str(restore_dir)],
        env=env,
        check=True,
    )

    def restored(orig: Path) -> Path:
        return restore_dir / str(orig).lstrip("/")

    assert not restored(ws.ghost_db).exists()
    assert restored(ws.ghost_bak).read_bytes() == ws.ghost_bak.read_bytes()
    assert restored(ws.fishnet_stats).read_text(encoding="utf-8") == '{"batches": 42}\n'
    staged_sql = restored(ws.staging_dir / "immich-db.sql")
    assert staged_sql.read_text(encoding="utf-8") == ws.immich_sql_text
    staged_src = restored(ws.staging_dir / "immich-db.source")
    assert staged_src.read_text(encoding="utf-8") == f"{ws.immich_dump_name}\n"


@pytest.mark.integration
def test_sandboxed_restic_rclone_backup_and_maintain_end_to_end() -> None:
    """Exercise backup-runner end-to-end against two local rclone alias remotes."""
    runner_bin = os.environ["BACKUP_RUNNER_BIN"]

    with tempfile.TemporaryDirectory(prefix="backup-e2e.") as tmp_name:
        ws = _init_e2e_workspace(Path(tmp_name))
        destinations = {"r2": "rclone:r2-repo:", "b2": "rclone:b2-repo:"}
        ws.write_cfg(destinations, ["--keep-last", "1"])

        # 1. Initial backup auto-initializes both repos, backs up all files, and cleans staging.
        ws.stage_immich()
        _ = subprocess.run([runner_bin, "--config", str(ws.cfg_path), "backup"], check=True)
        assert ws.staging_dir.is_dir()
        assert list(ws.staging_dir.iterdir()) == []

        for dest_name, repo in destinations.items():
            assert (
                _snapshot_count(
                    repo,
                    password_file=ws.password_file,
                    rclone_conf=ws.rclone_conf,
                    cache_dir=ws.cache_dir / dest_name,
                )
                == 1
            )
            _verify_restore(ws, dest_name, repo)

        # Verify the `exec` subcommand forwards flags verbatim to restic for a single destination.
        exec_res = subprocess.run(
            [runner_bin, "--config", str(ws.cfg_path), "exec", "r2", "--", "snapshots", "--json"],
            check=True,
            capture_output=True,
            text=True,
        )
        exec_snaps = cast("object", json.loads(exec_res.stdout))  # pyright: ignore[reportAny]
        assert isinstance(exec_snaps, list)
        assert len(cast("Sequence[object]", exec_snaps)) == 1

        # 2. Add a new path, back up again, then maintain with --keep-last 1.
        # --group-by host keeps both snapshots in one group so pruning leaves 1 snapshot.
        extra_file = ws.root / "extra.txt"
        _ = extra_file.write_text("added later\n", encoding="utf-8")
        _ = ws.files_from.write_text(
            ws.files_from.read_text(encoding="utf-8") + f"{extra_file}\n",
            encoding="utf-8",
        )
        ws.stage_immich()
        _ = subprocess.run([runner_bin, "--config", str(ws.cfg_path), "backup"], check=True)
        _ = subprocess.run([runner_bin, "--config", str(ws.cfg_path), "maintain"], check=True)

        for dest_name, repo in destinations.items():
            assert (
                _snapshot_count(
                    repo,
                    password_file=ws.password_file,
                    rclone_conf=ws.rclone_conf,
                    cache_dir=ws.cache_dir / dest_name,
                )
                == 1
            )

        # 3. Partial-failure isolation: break r2 while keeping b2 healthy.
        ws.write_cfg(
            {"r2": "rclone:nonexistent-remote:", "b2": "rclone:b2-repo:"},
            ["--keep-last", "1"],
        )
        ws.stage_immich()
        partial = subprocess.run(
            [runner_bin, "--config", str(ws.cfg_path), "backup"],
            check=False,
        )
        assert partial.returncode == 1
        assert list(ws.staging_dir.iterdir()) == []
        assert (
            _snapshot_count(
                "rclone:b2-repo:",
                password_file=ws.password_file,
                rclone_conf=ws.rclone_conf,
                cache_dir=ws.cache_dir / "b2",
            )
            == 2
        )
