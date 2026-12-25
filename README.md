# NixOS Configuration (`fv2`)

Personal NixOS flake configuration for host `fv2`.

## Principles

1. **Safety over simplicity** — Prioritize safety, strict static checks, and automated tests to prevent silent errors; keep things simple and readable whenever it does not sacrifice safety.
2. **Avoid unused things** — Remove dead configs, inputs, and abstractions; refactor later if needed.
3. **Prefer defaults** — Only override options actively relied on so `nixpkgs` updates apply improved defaults automatically.
4. **Keep relevant configs together** — Co-locate each service with its reverse proxy, monitoring, webhooks, secrets, persistence, scripts, and tests.
5. **Separate high-level and low-level configs** — Encapsulate low-level plumbing in reusable modules so host and service files stay readable at a glance.
6. **Test where applicable** — Enforce invariants, module behavior, config validation, formatting, static type checks, lints, and unit/integration tests via `nix flake check`.

## Layout

- `system/` — Base OS, hardware, Nix/auto-upgrade (`flake_lock.py`), and interactive shell for `fv2`.
- `services/` — High-level, self-contained service configurations.
- `modules/` — Low-level reusable NixOS modules and their co-located Python helpers/tests.
- `lib/` — Shared Nix helper functions (e.g. `python-script.nix` for packaging Python apps and integration checks).
- `scripts/` — Local desktop operator tools (`deploy.py`, `edit_secret.py`, `setup_local.py`) and the remote deploy helper (`deploy_remote.py`).
- `secrets/` — `age`-encrypted secrets and `recipients` (single source of truth for encryption and root SSH keys).
- `tests/` — Flake checks (evaluation invariants, port collision checks, NixOS `system.checks`, `ruff`, `basedpyright`, `pytest`, `treefmt`).

## Usage

```bash
# Run all checks, static analysis, formatting checks, and tests locally
nix flake check --no-write-lock-file

# Format Nix and Python files
nix fmt

# Install Homebrew dependencies expected by local host scripts (outside devcontainer)
./scripts/setup_local.py

# Edit or create an encrypted secret (requires rage + ~/.ssh/id_ed25519 + /dev/shm)
./scripts/edit_secret.py <secret-name>

# Sync to fv2, preview nix-diff, confirm, and apply in a single SSH session (--boot for next reboot)
./scripts/deploy.py [--boot]
```

> `flake.lock` is gitignored and auto-updated on `fv2` (`/nix/config/flake.lock`) by weekly `nixos-upgrade`.
