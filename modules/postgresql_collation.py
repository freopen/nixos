"""Reindex and refresh PostgreSQL database and used collations on version mismatch."""

from __future__ import annotations

import argparse
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Final, Protocol

import psycopg
from psycopg import sql

if TYPE_CHECKING:
    from collections.abc import Sequence
    from contextlib import AbstractContextManager

DEFAULT_LOCK_TIMEOUT: Final[str] = "5min"

_DATABASES_SQL: Final[str] = """
SELECT datname,
       datcollversion,
       pg_database_collation_actual_version(oid)
FROM pg_database
WHERE datallowconn
  AND datname <> 'template0'
ORDER BY CASE datname WHEN 'template1' THEN 0 WHEN 'postgres' THEN 1 ELSE 2 END, datname
"""

_MISMATCHED_COLLATIONS_SQL: Final[str] = """
SELECT DISTINCT
       n.nspname,
       c.collname,
       c.collversion,
       pg_collation_actual_version(c.oid)
FROM pg_depend d
JOIN pg_collation c
  ON d.refclassid = 'pg_collation'::regclass
 AND d.refobjid = c.oid
JOIN pg_namespace n ON n.oid = c.collnamespace
WHERE c.collversion IS NOT NULL
  AND c.collversion IS DISTINCT FROM pg_collation_actual_version(c.oid)
ORDER BY 1, 2
"""


class CollationRefreshError(RuntimeError):
    """Raised when collation refresh cannot proceed safely or verification fails."""


@dataclass(frozen=True, slots=True)
class DatabaseCollation:
    """Collation version state for a single PostgreSQL database."""

    name: str
    recorded: str | None
    actual: str | None

    @property
    def is_mismatched(self) -> bool:
        """Return True when a recorded collation version differs from the OS version."""
        return self.recorded is not None and self.recorded != self.actual


@dataclass(frozen=True, slots=True)
class UsedCollation:
    """A referenced ``pg_collation`` entry whose recorded version differs from the OS version."""

    schema: str
    name: str
    recorded: str
    actual: str | None

    @property
    def qualified_name(self) -> str:
        """Return human-readable ``schema.name`` label for log output."""
        return f"{self.schema}.{self.name}"


class DbBackend(Protocol):
    """Abstract database operations for host-free unit testing and real psycopg execution."""

    def is_in_recovery(self) -> bool: ...

    def list_databases(self) -> list[DatabaseCollation]: ...

    def list_mismatched_used_collations(self, dbname: str) -> list[UsedCollation]: ...

    def reindex_and_refresh(
        self,
        dbname: str,
        *,
        lock_timeout: str,
        refresh_database: bool,
        collations: Sequence[UsedCollation],
    ) -> None: ...


def _expect_str(value: object, field: str) -> str:
    if not isinstance(value, str):
        raise CollationRefreshError(f"Expected str for {field}, got {type(value).__name__}")
    return value


def _expect_optional_str(value: object, field: str) -> str | None:
    if value is not None and not isinstance(value, str):
        raise CollationRefreshError(f"Expected str | None for {field}, got {type(value).__name__}")
    return value


class PsycopgBackend:
    """PostgreSQL backend backed by libpq/psycopg3 with autocommit connections."""

    @staticmethod
    def _connect(dbname: str) -> AbstractContextManager[psycopg.Connection[tuple[object, ...]]]:
        return psycopg.connect(dbname=dbname, autocommit=True)

    def is_in_recovery(self) -> bool:
        """Return whether the PostgreSQL server is currently in recovery mode."""
        with self._connect("postgres") as conn, conn.cursor() as cur:
            _ = cur.execute("SELECT pg_is_in_recovery()")
            row = cur.fetchone()
            if row is None or not isinstance(row[0], bool):
                raise CollationRefreshError("Unexpected result from SELECT pg_is_in_recovery()")
            return row[0]

    def list_databases(self) -> list[DatabaseCollation]:
        """Query connectable databases and their recorded vs. actual collation versions."""
        with self._connect("postgres") as conn, conn.cursor() as cur:
            _ = cur.execute(_DATABASES_SQL)
            rows = cur.fetchall()
        return [
            DatabaseCollation(
                name=_expect_str(row[0], "datname"),
                recorded=_expect_optional_str(row[1], "datcollversion"),
                actual=_expect_optional_str(row[2], "pg_database_collation_actual_version"),
            )
            for row in rows
        ]

    def list_mismatched_used_collations(self, dbname: str) -> list[UsedCollation]:
        """Query referenced ``pg_collation`` rows in ``dbname`` with mismatched versions."""
        with self._connect(dbname) as conn, conn.cursor() as cur:
            _ = cur.execute(_MISMATCHED_COLLATIONS_SQL)
            rows = cur.fetchall()
        return [
            UsedCollation(
                schema=_expect_str(row[0], "nspname"),
                name=_expect_str(row[1], "collname"),
                recorded=_expect_str(row[2], "collversion"),
                actual=_expect_optional_str(row[3], "pg_collation_actual_version"),
            )
            for row in rows
        ]

    def reindex_and_refresh(
        self,
        dbname: str,
        *,
        lock_timeout: str,
        refresh_database: bool,
        collations: Sequence[UsedCollation],
    ) -> None:
        """Reindex ``dbname`` under ``lock_timeout`` and refresh mismatched collation metadata."""
        with self._connect(dbname) as conn, conn.cursor() as cur:
            _ = cur.execute("SELECT set_config('lock_timeout', %s, false)", (lock_timeout,))
            _ = cur.execute("SELECT set_config('statement_timeout', '0', false)")
            _ = cur.execute("SELECT set_config('client_connection_check_interval', '1s', false)")
            _ = cur.execute(sql.SQL("REINDEX DATABASE {}").format(sql.Identifier(dbname)))

            if refresh_database:
                print(f'Refreshing database collation version for "{dbname}"...')
                _ = cur.execute(
                    sql.SQL("ALTER DATABASE {} REFRESH COLLATION VERSION").format(
                        sql.Identifier(dbname)
                    )
                )

            if collations:
                print(f'Refreshing used collation versions in "{dbname}"...')
                for coll in collations:
                    _ = cur.execute(
                        sql.SQL("ALTER COLLATION {}.{} REFRESH VERSION").format(
                            sql.Identifier(coll.schema),
                            sql.Identifier(coll.name),
                        )
                    )


def _refresh_single_database(
    backend: DbBackend,
    db: DatabaseCollation,
    *,
    lock_timeout: str,
) -> bool:
    if db.is_mismatched and db.actual is None:
        raise CollationRefreshError(
            f'database "{db.name}" has recorded collation version "{db.recorded}" '
            "but OS reports NULL (missing locale?)."
        )

    used_mismatches = backend.list_mismatched_used_collations(db.name)
    for coll in used_mismatches:
        if coll.actual is None:
            raise CollationRefreshError(
                f'collation {coll.qualified_name} in database "{db.name}" has recorded '
                f'version "{coll.recorded}" but OS reports NULL (missing locale?).'
            )

    if not db.is_mismatched and not used_mismatches:
        return False

    if db.is_mismatched:
        print(
            f'Collation mismatch in database "{db.name}": recorded={db.recorded} actual={db.actual}'
        )
    for coll in used_mismatches:
        print(
            f'Used collation mismatch in database "{db.name}": '
            f"{coll.qualified_name} recorded={coll.recorded} actual={coll.actual}"
        )

    print(f'Reindexing database "{db.name}" (lock_timeout={lock_timeout})...')
    backend.reindex_and_refresh(
        db.name,
        lock_timeout=lock_timeout,
        refresh_database=db.is_mismatched,
        collations=used_mismatches,
    )
    return True


def _verify_no_mismatches(backend: DbBackend) -> None:
    for db in backend.list_databases():
        if db.is_mismatched:
            raise CollationRefreshError(
                f'database "{db.name}" still has collation mismatch after refresh '
                f"(recorded={db.recorded} actual={db.actual})."
            )
        remaining = backend.list_mismatched_used_collations(db.name)
        if remaining:
            names = ", ".join(c.qualified_name for c in remaining)
            raise CollationRefreshError(
                f'database "{db.name}" still has mismatched used collations after refresh: {names}'
            )


def refresh_collations(
    backend: DbBackend,
    *,
    lock_timeout: str,
    pgdata: Path | None = None,
) -> bool:
    """Inspect all databases, reindex and refresh on mismatch, and verify clean post-state.

    Returns ``True`` if at least one database was reindexed/refreshed, ``False`` if skipped
    or already up to date.
    """
    if pgdata is not None and (pgdata / "standby.signal").is_file():
        print(
            "Skipping collation refresh: PostgreSQL is in standby mode "
            f"({pgdata / 'standby.signal'} exists)."
        )
        return False

    if backend.is_in_recovery():
        print("Skipping collation refresh: PostgreSQL is in recovery mode.")
        return False

    refreshed_any = False
    for db in backend.list_databases():
        if _refresh_single_database(backend, db, lock_timeout=lock_timeout):
            refreshed_any = True

    if not refreshed_any:
        print("All PostgreSQL database and used collation versions are up to date.")
        return False

    _verify_no_mismatches(backend)
    print("Successfully reindexed and refreshed PostgreSQL collation versions.")
    return True


class _CliArgs(argparse.Namespace):
    lock_timeout: str


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Reindex and refresh PostgreSQL collations when version mismatches exist."
    )
    _ = parser.add_argument(
        "--lock-timeout",
        default=os.environ.get("LOCK_TIMEOUT", DEFAULT_LOCK_TIMEOUT),
        help="PostgreSQL lock_timeout applied during REINDEX DATABASE.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for postgresql-refresh-collation."""
    args = _build_parser().parse_args(argv, namespace=_CliArgs())
    pgdata_raw = os.environ.get("PGDATA", "")
    pgdata = Path(pgdata_raw) if pgdata_raw else None

    try:
        _ = refresh_collations(PsycopgBackend(), lock_timeout=args.lock_timeout, pgdata=pgdata)
    except (CollationRefreshError, psycopg.Error) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
