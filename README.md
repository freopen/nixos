# NixOS Configuration (`fv2`)

Personal NixOS flake configuration for host `fv2`.

## Principles

1. **Simple over complex** — Prefer the simpler approach when tradeoffs are acceptable.
2. **Avoid unused things** — Remove dead configs, inputs, and abstractions; refactor later if needed.
3. **Prefer defaults** — Only override options actively relied on so `nixpkgs` updates apply improved defaults automatically.
4. **Keep relevant configs together** — Co-locate each service with its reverse proxy, monitoring, webhooks, secrets, persistence, and special requirements.
5. **Separate high-level and low-level configs** — Encapsulate low-level plumbing in reusable modules so host and service files stay readable at a glance.
6. **Test where applicable** — Enforce invariants, module behavior, config validation, formatting, and scripts via `nix flake check`.

## Layout

- `system/` — Base OS, hardware, Nix/auto-upgrade, and interactive shell for `fv2`.
- `services/` — High-level, self-contained service configurations.
- `modules/` — Low-level reusable NixOS modules separating implementation details from `services/`.
- `pkgs/` — Local package definitions.
- `secrets/` — `age`-encrypted secrets and `recipients` (single source of truth for encryption and root SSH keys).
- `tests/` — Flake checks (evaluation invariants, port collision checks, NixOS `system.checks`, script unit tests, `shellcheck`, `nixfmt`).

## Usage

```bash
# Run all checks and tests locally
nix flake check --no-write-lock-file

# Format Nix files
nix fmt

# Edit or create an encrypted secret (requires rage + ~/.ssh/id_ed25519)
./edit-secret.sh <secret-name>

# Sync to fv2, inspect nix-diff, and apply (--boot to apply on next reboot)
./deploy.sh [--boot]
```

> `flake.lock` is gitignored and auto-updated on `fv2` (`/nix/config/flake.lock`) by weekly `nixos-upgrade`.
