"""Verify PEP 723 uv script headers and stdlib-only bootstrap invariants in scripts/."""

from __future__ import annotations

import ast
import importlib.metadata
import os
import re
import sys
import tomllib
from pathlib import Path
from typing import Final, cast

import pytest

SCRIPTS_DIR: Final[Path] = Path(__file__).resolve().parent
UV_SHEBANG: Final[str] = "#!/usr/bin/env -S uv run --script"
PYTHON_SHEBANG: Final[str] = "#!/usr/bin/env python3"
UV_SCRIPTS: Final[tuple[str, ...]] = ("deploy.py", "edit_secret.py")
BOOTSTRAP_SCRIPTS: Final[tuple[str, ...]] = ("setup_local.py",)

_PEP723_RE: Final[re.Pattern[str]] = re.compile(
    r"(?m)^# /// script$\s(?P<content>(^#(| .*)$\s)+)^# ///$"
)
_DIST_NAME_RE: Final[re.Pattern[str]] = re.compile(r"^[A-Za-z0-9._-]+")


def _parse_pep723(source: str) -> dict[str, object]:
    matches = list(_PEP723_RE.finditer(source))
    assert len(matches) == 1, "Expected exactly one PEP 723 '# /// script' metadata block"
    lines = [
        line[2:] if line.startswith("# ") else line[1:]
        for line in matches[0].group("content").splitlines()
    ]
    return cast("dict[str, object]", tomllib.loads("\n".join(lines)))  # pyright: ignore[reportAny]


@pytest.mark.parametrize("script_name", UV_SCRIPTS)
def test_uv_script_has_valid_pep723_metadata_synced_with_test_env(script_name: str) -> None:
    path = SCRIPTS_DIR / script_name
    source = path.read_text(encoding="utf-8")

    assert os.access(path, os.X_OK), f"{script_name} must be executable"
    assert source.splitlines()[0] == UV_SHEBANG

    meta = _parse_pep723(source)
    assert meta.get("requires-python") == ">=3.14"

    raw_deps = meta.get("dependencies")
    assert isinstance(raw_deps, list)
    deps = cast("list[object]", raw_deps)
    assert deps, f"{script_name} should declare its third-party dependencies"

    for entry in deps:
        assert isinstance(entry, str)
        match = _DIST_NAME_RE.match(entry)
        assert match is not None, f"Invalid PEP 508 dependency specifier: {entry!r}"
        assert ">=" in entry, f"Dependency {entry!r} in {script_name} must specify a lower bound"
        assert "<" in entry, f"Dependency {entry!r} in {script_name} must specify an upper bound"
        dist_name = match.group(0)
        # Ensure Nix pythonTestEnv includes every uv dependency so offline checks match runtime.
        _ = importlib.metadata.distribution(dist_name)


@pytest.mark.parametrize("script_name", BOOTSTRAP_SCRIPTS)
def test_bootstrap_script_is_stdlib_only(script_name: str) -> None:
    path = SCRIPTS_DIR / script_name
    source = path.read_text(encoding="utf-8")

    assert os.access(path, os.X_OK), f"{script_name} must be executable"
    assert source.splitlines()[0] == PYTHON_SHEBANG

    tree = ast.parse(source, filename=str(path))
    imported: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            imported.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom) and node.module is not None and node.level == 0:
            imported.add(node.module.split(".")[0])

    non_stdlib = sorted(imported - sys.stdlib_module_names)
    assert non_stdlib == [], f"{script_name} must only import stdlib modules, found: {non_stdlib}"


def test_every_non_test_script_is_classified() -> None:
    actual = sorted(p.name for p in SCRIPTS_DIR.glob("*.py") if not p.name.startswith("test_"))
    expected = sorted((*UV_SCRIPTS, *BOOTSTRAP_SCRIPTS))
    assert actual == expected
