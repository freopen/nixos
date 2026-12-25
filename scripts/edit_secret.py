#!/usr/bin/env python3
"""Decrypt, edit in /dev/shm, and atomically re-encrypt an age secret."""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Final

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence
    from types import FrameType

DEFAULT_SHM_DIR: Final[Path] = Path("/dev/shm")  # noqa: S108
_SECRET_NAME_RE: Final[re.Pattern[str]] = re.compile(r"^[A-Za-z0-9._-]+$")


class SecretEditError(RuntimeError):
    """Raised when preconditions or secret editing operations fail."""


def validate_secret_name(name: str) -> str:
    """Validate that ``name`` is a safe single path component."""
    if not name or name in {".", ".."} or _SECRET_NAME_RE.fullmatch(name) is None:
        raise SecretEditError(
            "Secret name must be non-empty and contain only letters, digits, '.', '_', or '-'"
        )
    return name


def parse_editor_command(env: Mapping[str, str]) -> list[str]:
    """Parse ``$EDITOR`` with shell-like splitting (e.g. ``nvim -n``).

    Avoid GUI editors (such as VS Code) that persist local history or hot-exit backups to disk
    outside ``/dev/shm``.
    """
    raw = env.get("EDITOR", "").strip()
    if not raw:
        raise SecretEditError("EDITOR must be set")
    try:
        parts = shlex.split(raw)
    except ValueError as exc:
        raise SecretEditError(f"Invalid EDITOR value: {exc}") from exc
    if not parts:
        raise SecretEditError("EDITOR must be set")
    return parts


def _install_signal_handlers() -> None:
    def _handle_signal(signum: int, _frame: FrameType | None) -> None:
        raise SystemExit(128 + signum)

    for sig in (signal.SIGHUP, signal.SIGTERM):
        _ = signal.signal(sig, _handle_signal)


def _sha256_file(path: Path) -> bytes:
    with path.open("rb") as file_obj:
        return hashlib.file_digest(file_obj, "sha256").digest()


def _encrypt_to_target(
    plaintext_path: Path,
    *,
    secret_dir: Path,
    secret_path: Path,
    validated_name: str,
    recipients_path: Path,
    rage_bin: str,
) -> None:
    ct_fd, ct_name = tempfile.mkstemp(prefix=f".{validated_name}.age.", dir=secret_dir)
    ciphertext_path: Path | None = Path(ct_name)
    try:
        with os.fdopen(ct_fd, "wb") as ct_file:
            _ = subprocess.run(
                [
                    rage_bin,
                    "--encrypt",
                    "--recipients-file",
                    str(recipients_path),
                    str(plaintext_path),
                ],
                stdout=ct_file,
                check=True,
            )
            ct_file.flush()
            os.fsync(ct_file.fileno())
        _ = ciphertext_path.replace(secret_path)
        ciphertext_path = None
    finally:
        if ciphertext_path is not None:
            ciphertext_path.unlink(missing_ok=True)


def edit_secret(
    name: str,
    *,
    repo_dir: Path,
    env: Mapping[str, str] | None = None,
    shm_dir: Path = DEFAULT_SHM_DIR,
    identity: Path | None = None,
    rage_bin: str = "rage",
) -> Path | None:
    """Decrypt ``secrets/<name>.age`` into ``shm_dir``, open ``$EDITOR``, and re-encrypt.

    Returns the written ``Path``, or ``None`` if no changes were made or a new secret was empty.
    """
    validated_name = validate_secret_name(name)
    active_env = dict(os.environ if env is None else env)
    editor_cmd = parse_editor_command(active_env)

    if shutil.which(rage_bin) is None and not Path(rage_bin).is_file():
        raise SecretEditError(
            f"Required binary '{rage_bin}' not found on PATH. Run ./scripts/setup_local.py first."
        )

    secret_dir = repo_dir / "secrets"
    secret_path = secret_dir / f"{validated_name}.age"
    recipients_path = secret_dir / "recipients"
    identity_path = identity if identity is not None else Path.home() / ".ssh" / "id_ed25519"
    existed = secret_path.exists()

    if not recipients_path.is_file() or not os.access(recipients_path, os.R_OK):
        raise SecretEditError(f"Recipients file is not readable: {recipients_path}")

    if not shm_dir.is_dir() or not os.access(shm_dir, os.W_OK):
        raise SecretEditError(f"{shm_dir} is unavailable; refusing to store plaintext on disk")

    if existed and not identity_path.is_file():
        raise SecretEditError(f"SSH identity not found for decryption: {identity_path}")

    old_umask = os.umask(0o077)
    plaintext_path: Path | None = None
    try:
        pt_fd, pt_name = tempfile.mkstemp(prefix="edit-secret.", dir=shm_dir)
        plaintext_path = Path(pt_name)

        if existed:
            with os.fdopen(pt_fd, "wb") as pt_file:
                _ = subprocess.run(
                    [
                        rage_bin,
                        "--decrypt",
                        "--identity",
                        str(identity_path),
                        str(secret_path),
                    ],
                    stdout=pt_file,
                    check=True,
                )
        else:
            os.close(pt_fd)

        before_digest = _sha256_file(plaintext_path)

        editor_env = {**active_env, "TMPDIR": str(shm_dir)}
        _ = subprocess.run([*editor_cmd, str(plaintext_path)], env=editor_env, check=True)

        if not existed and plaintext_path.stat().st_size == 0:
            print("Aborted: empty secret not written.")
            return None
        if existed and _sha256_file(plaintext_path) == before_digest:
            print("No changes made; secret left untouched.")
            return None

        _encrypt_to_target(
            plaintext_path,
            secret_dir=secret_dir,
            secret_path=secret_path,
            validated_name=validated_name,
            recipients_path=recipients_path,
            rage_bin=rage_bin,
        )
        return secret_path
    finally:
        _ = os.umask(old_umask)
        if plaintext_path is not None:
            plaintext_path.unlink(missing_ok=True)


class _CliArgs(argparse.Namespace):
    secret_name: str
    repo_dir: Path


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Decrypt, edit in /dev/shm, and atomically re-encrypt an age secret."
    )
    _ = parser.add_argument("secret_name", help="Secret basename (without .age suffix).")
    _ = parser.add_argument(
        "--repo-dir",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the local NixOS flake repository.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for editing secrets."""
    _install_signal_handlers()
    args = _build_parser().parse_args(argv, namespace=_CliArgs())
    try:
        _ = edit_secret(args.secret_name, repo_dir=args.repo_dir.resolve())
    except (SecretEditError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
