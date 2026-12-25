"""Host-free unit tests for scripts/setup_local.py."""

from __future__ import annotations

import subprocess
from typing import TYPE_CHECKING

import pytest

from setup_local import SetupError, setup_local_dependencies

if TYPE_CHECKING:
    from collections.abc import Sequence


def test_skips_system_installed_binaries_and_installs_only_missing() -> None:
    installed_cmds: list[list[str]] = []
    available: set[str] = {"brew", "python3", "ssh", "rsync"}

    def fake_which(name: str) -> str | None:
        return f"/usr/bin/{name}" if name in available else None

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]:
        assert check is True
        installed_cmds.append(list(args))
        available.add("rage")
        return subprocess.CompletedProcess(list(args), 0, stdout="", stderr="")

    installed = setup_local_dependencies(
        which=fake_which,
        runner=fake_runner,
        python_version=(3, 15),
    )

    assert installed == ["rage"]
    assert installed_cmds == [["/usr/bin/brew", "install", "rage"]]


def test_skips_brew_completely_when_all_binaries_already_on_path() -> None:
    called = False

    def fake_which(name: str) -> str | None:
        return None if name == "brew" else f"/usr/bin/{name}"

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]:
        nonlocal called
        _ = check
        called = True
        return subprocess.CompletedProcess(list(args), 0, stdout="", stderr="")

    installed = setup_local_dependencies(
        which=fake_which,
        runner=fake_runner,
        python_version=(3, 15),
    )

    assert installed == []
    assert not called


def test_dry_run_does_not_invoke_brew_install() -> None:
    called = False

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]:
        nonlocal called
        _ = check
        called = True
        return subprocess.CompletedProcess(list(args), 0, stdout="", stderr="")

    missing = setup_local_dependencies(
        dry_run=True,
        which=lambda name: "/opt/homebrew/bin/brew" if name == "brew" else None,
        runner=fake_runner,
        python_version=(3, 15),
    )

    assert missing == ["rage", "rsync"]
    assert not called


def test_fails_when_brew_missing_and_tools_missing() -> None:
    with pytest.raises(SetupError, match="Homebrew"):
        _ = setup_local_dependencies(which=lambda _name: None, python_version=(3, 15))


def test_fails_when_python_too_old() -> None:
    with pytest.raises(SetupError, match="Python"):
        _ = setup_local_dependencies(python_version=(3, 10))


def test_fails_when_required_binary_missing_after_install() -> None:
    def fake_which(name: str) -> str | None:
        return None if name == "ssh" else f"/usr/bin/{name}"

    def fake_runner(args: Sequence[str], *, check: bool) -> subprocess.CompletedProcess[str]:
        _ = check
        return subprocess.CompletedProcess(list(args), 0, stdout="", stderr="")

    with pytest.raises(SetupError, match="ssh"):
        _ = setup_local_dependencies(
            which=fake_which,
            runner=fake_runner,
            python_version=(3, 15),
        )
