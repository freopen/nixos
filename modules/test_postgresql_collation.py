"""Unit tests (mocked backend) and sandboxed PostgreSQL integration test for collation refresh."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, LiteralString

import psycopg
import pytest

from postgresql_collation import (
    CollationRefreshError,
    DatabaseCollation,
    PsycopgBackend,
    UsedCollation,
    main,
    refresh_collations,
)

if TYPE_CHECKING:
    from collections.abc import Sequence


@dataclass(slots=True)
class _FakeBackend:
    in_recovery: bool = False
    databases: list[DatabaseCollation] = field(default_factory=list)
    used_collations: dict[str, list[UsedCollation]] = field(default_factory=dict)
    reindexed: list[tuple[str, str, bool, list[str]]] = field(default_factory=list)
    clear_on_refresh: bool = True

    def is_in_recovery(self) -> bool:
        return self.in_recovery

    def list_databases(self) -> list[DatabaseCollation]:
        return list(self.databases)

    def list_mismatched_used_collations(self, dbname: str) -> list[UsedCollation]:
        return list(self.used_collations.get(dbname, []))

    def reindex_and_refresh(
        self,
        dbname: str,
        *,
        lock_timeout: str,
        refresh_database: bool,
        collations: Sequence[UsedCollation],
    ) -> None:
        self.reindexed.append(
            (dbname, lock_timeout, refresh_database, [c.qualified_name for c in collations])
        )
        if not self.clear_on_refresh:
            return
        if refresh_database:
            self.databases = [
                DatabaseCollation(name=d.name, recorded=d.actual, actual=d.actual)
                if d.name == dbname
                else d
                for d in self.databases
            ]
        if collations:
            self.used_collations[dbname] = []


def test_skips_when_standby_signal_present(tmp_path: Path) -> None:
    _ = (tmp_path / "standby.signal").write_text("")
    backend = _FakeBackend(
        databases=[DatabaseCollation(name="immich", recorded="2.00", actual="2.40")],
    )
    assert refresh_collations(backend, lock_timeout="5min", pgdata=tmp_path) is False
    assert backend.reindexed == []


def test_skips_when_in_recovery() -> None:
    backend = _FakeBackend(
        in_recovery=True,
        databases=[DatabaseCollation(name="immich", recorded="2.00", actual="2.40")],
    )
    assert refresh_collations(backend, lock_timeout="5min") is False
    assert backend.reindexed == []


def test_noop_when_all_collations_match() -> None:
    backend = _FakeBackend(
        databases=[
            DatabaseCollation(name="template1", recorded="2.40", actual="2.40"),
            DatabaseCollation(name="postgres", recorded="2.40", actual="2.40"),
            DatabaseCollation(name="untracked", recorded=None, actual=None),
        ],
    )
    assert refresh_collations(backend, lock_timeout="5min") is False
    assert backend.reindexed == []


def test_fails_loudly_on_missing_database_locale() -> None:
    backend = _FakeBackend(
        databases=[DatabaseCollation(name="immich", recorded="2.40", actual=None)],
    )
    with pytest.raises(CollationRefreshError, match="missing locale"):
        _ = refresh_collations(backend, lock_timeout="5min")
    assert backend.reindexed == []


def test_fails_loudly_on_missing_used_collation_locale() -> None:
    backend = _FakeBackend(
        databases=[DatabaseCollation(name="immich", recorded="2.40", actual="2.40")],
        used_collations={
            "immich": [
                UsedCollation(schema_name="public", name="custom_en", recorded="2.40", actual=None)
            ],
        },
    )
    with pytest.raises(CollationRefreshError, match="missing locale"):
        _ = refresh_collations(backend, lock_timeout="5min")
    assert backend.reindexed == []


def test_reindexes_and_refreshes_database_and_used_collations() -> None:
    backend = _FakeBackend(
        databases=[
            DatabaseCollation(name="template1", recorded="2.00", actual="2.40"),
            DatabaseCollation(name="immich", recorded="2.40", actual="2.40"),
        ],
        used_collations={
            "immich": [
                UsedCollation(schema_name="public", name="custom_en", recorded="1.0", actual="2.40")
            ],
        },
    )
    assert refresh_collations(backend, lock_timeout="2min") is True
    assert backend.reindexed == [
        ("template1", "2min", True, []),
        ("immich", "2min", False, ["public.custom_en"]),
    ]


def test_fails_if_mismatch_remains_after_refresh() -> None:
    backend = _FakeBackend(
        databases=[DatabaseCollation(name="immich", recorded="2.00", actual="2.40")],
        clear_on_refresh=False,
    )
    with pytest.raises(CollationRefreshError, match="still has collation mismatch"):
        _ = refresh_collations(backend, lock_timeout="5min")


def test_main_formats_psycopg_error_cleanly(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    settings_file = tmp_path / "settings.json"
    _ = settings_file.write_text(
        json.dumps({"pgdata": str(tmp_path), "lock_timeout": "5min"}),
        encoding="utf-8",
    )

    def failing_recovery(_self: PsycopgBackend) -> bool:
        raise psycopg.OperationalError("connection refused")

    monkeypatch.setattr(PsycopgBackend, "is_in_recovery", failing_recovery)
    assert main(["--settings", str(settings_file)]) == 1
    captured = capsys.readouterr()
    assert "ERROR: connection refused" in captured.err


def _scalar_str(
    conn: psycopg.Connection[tuple[object, ...]],
    query: LiteralString,
    params: Sequence[object] = (),
) -> str:
    with conn.cursor() as cur:
        _ = cur.execute(query, params)
        row = cur.fetchone()
        assert row is not None
        assert isinstance(row[0], str)
        return row[0]


def _relfilenode(conn: psycopg.Connection[tuple[object, ...]], relname: str) -> int:
    with conn.cursor() as cur:
        _ = cur.execute("SELECT relfilenode::bigint FROM pg_class WHERE relname = %s", (relname,))
        row = cur.fetchone()
        assert row is not None
        assert isinstance(row[0], int)
        return row[0]


def _seed_test_databases(sockdir: Path, *, has_vchord: bool) -> str:
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        actual_ver = _scalar_str(
            pg_conn,
            "SELECT pg_database_collation_actual_version(oid) "
            "FROM pg_database WHERE datname = 'postgres'",
        )
        assert actual_ver
        _ = pg_conn.execute("CREATE DATABASE immich")

    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=True
    ) as immich_conn:
        _ = immich_conn.execute("""
            CREATE TABLE items (id int PRIMARY KEY, name text NOT NULL);
            CREATE INDEX items_name_idx ON items (name);
            INSERT INTO items VALUES (1, 'alpha'), (2, 'beta'), (3, 'gamma');

            CREATE COLLATION public.custom_en_utf8 (provider = libc, locale = 'en_US.UTF-8');
            CREATE TABLE localized (
                id int PRIMARY KEY,
                label text COLLATE public.custom_en_utf8
            );
            CREATE INDEX localized_label_idx ON localized (label);
            INSERT INTO localized VALUES (1, 'one'), (2, 'two');
        """)
        if has_vchord:
            _ = immich_conn.execute("""
                CREATE EXTENSION vector;
                CREATE EXTENSION vchord;
                CREATE TABLE embeddings (id int PRIMARY KEY, emb vector(4));
                CREATE INDEX embeddings_vchord_idx
                  ON embeddings USING vchordrq (emb vector_l2_ops);
                INSERT INTO embeddings VALUES (1, '[1,2,3,4]'), (2, '[4,3,2,1]');
            """)
    return actual_ver


def _verify_database_mismatch_flow(
    sockdir: Path,
    refresh_bin: str,
    env: dict[str, str],
    actual_ver: str,
) -> None:
    # 1. Clean state: script must be a no-op (index relfilenodes unchanged).
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=True
    ) as immich_conn:
        node_before = _relfilenode(immich_conn, "items_name_idx")
        _ = subprocess.run([refresh_bin], env=env, check=True)
        assert _relfilenode(immich_conn, "items_name_idx") == node_before

    # 2. Simulate glibc bump across template1, postgres, and immich.
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        _ = pg_conn.execute(
            "UPDATE pg_database SET datcollversion = '2.00' "
            "WHERE datname IN ('template1', 'postgres', 'immich')"
        )

    _ = subprocess.run([refresh_bin], env=env, check=True)

    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=True
    ) as immich_conn:
        assert _relfilenode(immich_conn, "items_name_idx") != node_before

    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        for db in ("template1", "postgres", "immich"):
            assert (
                _scalar_str(
                    pg_conn, "SELECT datcollversion FROM pg_database WHERE datname = %s", (db,)
                )
                == actual_ver
            )

    warn_res = subprocess.run(
        ["psql", "-X", "-d", "immich", "-c", "SELECT 1;"],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert "collation version mismatch" not in warn_res.stderr


def _verify_used_vs_unused_collations(
    sockdir: Path,
    refresh_bin: str,
    env: dict[str, str],
    actual_ver: str,
) -> None:
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=True
    ) as immich_conn:
        _ = immich_conn.execute("""
            CREATE COLLATION public.unused_en_utf8 (provider = libc, locale = 'en_US.UTF-8');
            UPDATE pg_collation
            SET collversion = '0.0'
            WHERE collname IN ('custom_en_utf8', 'unused_en_utf8');
        """)
        loc_before = _relfilenode(immich_conn, "localized_label_idx")

    _ = subprocess.run([refresh_bin], env=env, check=True)

    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=True
    ) as immich_conn:
        loc_after = _relfilenode(immich_conn, "localized_label_idx")
        assert loc_after != loc_before
        assert (
            _scalar_str(
                immich_conn,
                "SELECT collversion FROM pg_collation WHERE collname = 'custom_en_utf8'",
            )
            == actual_ver
        )
        assert (
            _scalar_str(
                immich_conn,
                "SELECT collversion FROM pg_collation WHERE collname = 'unused_en_utf8'",
            )
            == "0.0"
        )
        # Re-running with only the unused collation mismatched must be a no-op.
        _ = subprocess.run([refresh_bin], env=env, check=True)
        assert _relfilenode(immich_conn, "localized_label_idx") == loc_after


def _verify_lock_timeout_and_standby(
    sockdir: Path,
    pgdata: Path,
    refresh_bin: str,
    env: dict[str, str],
    actual_ver: str,
) -> None:
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        _ = pg_conn.execute(
            "UPDATE pg_database SET datcollversion = '2.00' WHERE datname = 'immich'"
        )

    # 4. Fail-safe: lock timeout exits non-zero and leaves datcollversion unchanged.
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="immich", autocommit=False
    ) as lock_conn:
        _ = lock_conn.execute("LOCK TABLE items IN ACCESS EXCLUSIVE MODE")
        with psycopg.connect(
            host=str(sockdir), user="postgres", dbname="immich", autocommit=True
        ) as probe_conn:
            for _ in range(50):
                with probe_conn.cursor() as cur:
                    _ = cur.execute(
                        "SELECT count(*) FROM pg_locks "
                        "WHERE relation = 'items'::regclass "
                        "AND mode = 'AccessExclusiveLock' AND granted"
                    )
                    row = cur.fetchone()
                    if row is not None and isinstance(row[0], int) and row[0] >= 1:
                        break
                time.sleep(0.05)

        failed = subprocess.run(
            [refresh_bin, "--lock-timeout", "1s"],
            env=env,
            capture_output=True,
            check=False,
        )
        assert failed.returncode != 0

    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        assert (
            _scalar_str(pg_conn, "SELECT datcollversion FROM pg_database WHERE datname = 'immich'")
            == "2.00"
        )

    # 5. Standby mode skips cleanly without modifying mismatched metadata.
    standby_file = pgdata / "standby.signal"
    _ = standby_file.write_text("")
    _ = subprocess.run([refresh_bin], env=env, check=True)
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        assert (
            _scalar_str(pg_conn, "SELECT datcollversion FROM pg_database WHERE datname = 'immich'")
            == "2.00"
        )
    standby_file.unlink()

    # Final recovery run succeeds once lock and standby.signal are gone.
    _ = subprocess.run([refresh_bin], env=env, check=True)
    with psycopg.connect(
        host=str(sockdir), user="postgres", dbname="postgres", autocommit=True
    ) as pg_conn:
        assert (
            _scalar_str(pg_conn, "SELECT datcollversion FROM pg_database WHERE datname = 'immich'")
            == actual_ver
        )


@pytest.mark.integration
def test_sandboxed_postgresql_collation_refresh_end_to_end() -> None:
    """Exercise the packaged binary against a real ephemeral PostgreSQL instance."""
    refresh_bin = os.environ["PG_REFRESH_BIN"]
    pg_pkg_dir = Path(os.environ["PG_PACKAGE_DIR"])
    has_vchord = (pg_pkg_dir / "lib" / "vchord.so").is_file()

    # Keep the Unix socket path short (< 107 bytes on Linux); Nix sandbox /tmp is isolated.
    with tempfile.TemporaryDirectory(prefix="pgcoll.", dir="/tmp") as tmp_name:
        tmp_dir = Path(tmp_name)
        pgdata = tmp_dir / "data"
        sockdir = tmp_dir / "sock"
        pg_log = tmp_dir / "pg.log"
        sockdir.mkdir()

        _ = subprocess.run(
            [
                "initdb",
                "-D",
                str(pgdata),
                "-U",
                "postgres",
                "--encoding=UTF8",
                "--locale=en_US.UTF-8",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )

        preload = "vchord.so" if has_vchord else ""
        pg_opts = f"-k {sockdir} -h '' -c shared_preload_libraries='{preload}'"
        start_res = subprocess.run(
            ["pg_ctl", "-D", str(pgdata), "-l", str(pg_log), "-o", pg_opts, "start"],
            check=False,
        )
        if start_res.returncode != 0:
            if pg_log.is_file():
                print(pg_log.read_text(encoding="utf-8"), file=sys.stderr)
            raise AssertionError(f"pg_ctl start failed with rc={start_res.returncode}")

        settings_file = tmp_dir / "settings.json"
        _ = settings_file.write_text(
            json.dumps({"pgdata": str(pgdata), "lock_timeout": "5min"}),
            encoding="utf-8",
        )
        env = {
            **os.environ,
            "PGHOST": str(sockdir),
            "PGUSER": "postgres",
            "POSTGRESQL_REFRESH_COLLATION_SETTINGS": str(settings_file),
        }

        try:
            actual_ver = _seed_test_databases(sockdir, has_vchord=has_vchord)
            _verify_database_mismatch_flow(sockdir, refresh_bin, env, actual_ver)
            _verify_used_vs_unused_collations(sockdir, refresh_bin, env, actual_ver)
            _verify_lock_timeout_and_standby(sockdir, pgdata, refresh_bin, env, actual_ver)
        finally:
            if (pgdata / "postmaster.pid").is_file():
                _ = subprocess.run(
                    ["pg_ctl", "-D", str(pgdata), "-m", "immediate", "stop"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
