"""Host-free unit tests for scripts/edit_secret.py."""

from __future__ import annotations

import stat
import sys
from typing import TYPE_CHECKING

import pytest
from plumbum import ProcessExecutionError

from edit_secret import SecretEditError, edit_secret, parse_editor_command, validate_secret_name

if TYPE_CHECKING:
    from pathlib import Path


def _make_executable(path: Path, body: str) -> Path:
    _ = path.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


def _make_fake_rage(tmp_path: Path, *, fail_encrypt: bool = False) -> Path:
    body = (
        "from pathlib import Path\n"
        "import sys\n"
        "args = sys.argv[1:]\n"
        "target = Path(args[-1])\n"
        "if '--decrypt' in args:\n"
        "    data = target.read_bytes()\n"
        "    assert data.startswith(b'ENC:')\n"
        "    sys.stdout.buffer.write(data.removeprefix(b'ENC:'))\n"
        "elif '--encrypt' in args:\n"
        + (
            "    sys.exit(1)\n"
            if fail_encrypt
            else "    sys.stdout.buffer.write(b'ENC:' + target.read_bytes())\n"
        )
        + "else:\n    sys.exit(2)\n"
    )
    return _make_executable(tmp_path / "fake-rage.py", body)


def _make_fake_editor(tmp_path: Path, *, fail: bool = False, noop: bool = False) -> Path:
    action = (
        "sys.exit(1)\n"
        if fail
        else "pass\n"
        if noop
        else "path.write_text(path.read_text() + f'{prefix}edited\\n', encoding='utf-8')\n"
    )
    body = (
        "from pathlib import Path\n"
        "import os, sys\n"
        "assert 'TMPDIR' in os.environ\n"
        "path = Path(sys.argv[-1])\n"
        "prefix = sys.argv[1] if len(sys.argv) > 2 else ''\n"
        f"{action}"
    )
    return _make_executable(tmp_path / "fake-editor.py", body)


@pytest.mark.parametrize(
    "bad_name",
    ["", ".", "..", "a/b", "../x", "space name", "foo;bar"],
)
def test_validate_secret_name_rejects_unsafe_values(bad_name: str) -> None:
    with pytest.raises(SecretEditError):
        _ = validate_secret_name(bad_name)


def test_parse_editor_command_supports_flags() -> None:
    assert parse_editor_command({"EDITOR": "nvim -n -u NONE"}) == [
        "nvim",
        "-n",
        "-u",
        "NONE",
    ]


def test_parse_editor_command_requires_non_empty() -> None:
    with pytest.raises(SecretEditError, match="EDITOR must be set"):
        _ = parse_editor_command({})


def test_edit_secret_creates_new_secret_and_cleans_shm(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    shm = tmp_path / "shm"
    shm.mkdir()
    identity = tmp_path / "id_ed25519"
    _ = identity.write_text("fake-key")

    fake_rage = _make_fake_rage(tmp_path)
    fake_editor = _make_fake_editor(tmp_path)

    out = edit_secret(
        "demo",
        repo_dir=repo,
        env={"EDITOR": f"{fake_editor} --flag:"},
        shm_dir=shm,
        identity=identity,
        rage_bin=str(fake_rage),
    )

    assert out is not None
    assert out == repo / "secrets" / "demo.age"
    assert out.read_bytes() == b"ENC:--flag:edited\n"
    assert list(shm.iterdir()) == []


def test_edit_secret_decrypts_and_updates_existing_secret(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    _ = (repo / "secrets" / "demo.age").write_bytes(b"ENC:original\n")
    shm = tmp_path / "shm"
    shm.mkdir()
    identity = tmp_path / "id_ed25519"
    _ = identity.write_text("fake-key")

    fake_rage = _make_fake_rage(tmp_path)
    fake_editor = _make_fake_editor(tmp_path)

    out = edit_secret(
        "demo",
        repo_dir=repo,
        env={"EDITOR": str(fake_editor)},
        shm_dir=shm,
        identity=identity,
        rage_bin=str(fake_rage),
    )

    assert out is not None
    assert out == repo / "secrets" / "demo.age"
    assert out.read_bytes() == b"ENC:original\nedited\n"
    assert list(shm.iterdir()) == []


def test_edit_secret_skips_reencrypt_when_unchanged(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    secret = repo / "secrets" / "demo.age"
    _ = secret.write_bytes(b"ENC:original\n")
    shm = tmp_path / "shm"
    shm.mkdir()
    identity = tmp_path / "id_ed25519"
    _ = identity.write_text("fake-key")

    # Encrypt would fail if invoked, proving re-encryption was skipped.
    fake_rage = _make_fake_rage(tmp_path, fail_encrypt=True)
    fake_editor = _make_fake_editor(tmp_path, noop=True)

    out = edit_secret(
        "demo",
        repo_dir=repo,
        env={"EDITOR": str(fake_editor)},
        shm_dir=shm,
        identity=identity,
        rage_bin=str(fake_rage),
    )

    assert out is None
    assert secret.read_bytes() == b"ENC:original\n"
    assert list(shm.iterdir()) == []


def test_edit_secret_does_not_create_empty_new_secret(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    shm = tmp_path / "shm"
    shm.mkdir()

    fake_rage = _make_fake_rage(tmp_path, fail_encrypt=True)
    fake_editor = _make_fake_editor(tmp_path, noop=True)

    out = edit_secret(
        "demo",
        repo_dir=repo,
        env={"EDITOR": str(fake_editor)},
        shm_dir=shm,
        rage_bin=str(fake_rage),
    )

    assert out is None
    assert not (repo / "secrets" / "demo.age").exists()
    assert list(shm.iterdir()) == []


def test_edit_secret_cleans_plaintext_and_preserves_secret_on_editor_failure(
    tmp_path: Path,
) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    secret = repo / "secrets" / "demo.age"
    _ = secret.write_bytes(b"ENC:original\n")
    shm = tmp_path / "shm"
    shm.mkdir()
    identity = tmp_path / "id_ed25519"
    _ = identity.write_text("fake-key")

    fake_rage = _make_fake_rage(tmp_path)
    fake_editor = _make_fake_editor(tmp_path, fail=True)

    with pytest.raises(ProcessExecutionError):
        _ = edit_secret(
            "demo",
            repo_dir=repo,
            env={"EDITOR": str(fake_editor)},
            shm_dir=shm,
            identity=identity,
            rage_bin=str(fake_rage),
        )

    assert secret.read_bytes() == b"ENC:original\n"
    assert list(shm.iterdir()) == []


def test_edit_secret_cleans_temp_ciphertext_on_encrypt_failure(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    shm = tmp_path / "shm"
    shm.mkdir()
    identity = tmp_path / "id_ed25519"
    _ = identity.write_text("fake-key")

    fake_rage = _make_fake_rage(tmp_path, fail_encrypt=True)
    fake_editor = _make_fake_editor(tmp_path)

    with pytest.raises(ProcessExecutionError):
        _ = edit_secret(
            "demo",
            repo_dir=repo,
            env={"EDITOR": str(fake_editor)},
            shm_dir=shm,
            identity=identity,
            rage_bin=str(fake_rage),
        )

    assert list(shm.iterdir()) == []
    assert [p.name for p in (repo / "secrets").iterdir()] == ["recipients"]


def test_edit_secret_rejects_missing_shm_dir(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    (repo / "secrets").mkdir(parents=True)
    _ = (repo / "secrets" / "recipients").write_text("ssh-ed25519 AAAA test\n")
    fake_rage = _make_fake_rage(tmp_path)

    with pytest.raises(SecretEditError, match="refusing to store plaintext"):
        _ = edit_secret(
            "demo",
            repo_dir=repo,
            env={"EDITOR": "nvim"},
            shm_dir=tmp_path / "nonexistent-shm",
            rage_bin=str(fake_rage),
        )
