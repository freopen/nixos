{
  lib,
  nixpkgs,
  pkgs,
  ...
}:
let
  refreshFlakeLock = pkgs.writeShellApplication {
    name = "refresh-flake-lock";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.nix
    ];
    text = ''
      flake_dir="''${FLAKE_DIR:-/nix/config}"
      nix_bin="''${NIX_BIN:-nix}"
      lock="$flake_dir/flake.lock"
      backup="$flake_dir/flake.lock.bak.$(date +%F)"

      cp --preserve=mode,ownership,timestamps "$lock" "$backup"
      restore() {
        cp --preserve=mode,ownership,timestamps "$backup" "$lock"
      }
      trap restore ERR

      shopt -s nullglob
      backups=("$flake_dir"/flake.lock.bak.????-??-??)
      if (( ''${#backups[@]} > 5 )); then
        rm -- "''${backups[@]:0:''${#backups[@]}-5}"
      fi

      "$nix_bin" flake update --flake "$flake_dir"
    '';
  };

  rollbackFlakeLock = pkgs.writeShellApplication {
    name = "rollback-flake-lock";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      flake_dir="''${FLAKE_DIR:-/nix/config}"
      lock="$flake_dir/flake.lock"

      shopt -s nullglob
      backups=("$flake_dir"/flake.lock.bak.????-??-??)
      if (( ''${#backups[@]} > 0 )); then
        backup="''${backups[-1]}"
        cp --preserve=mode,ownership,timestamps "$backup" "$lock"
      fi
    '';
  };

  mockNix = pkgs.writeShellScript "mock-nix" ''
    set -euo pipefail
    if [[ "''${MOCK_FAIL:-0}" == "1" ]]; then
      echo "corrupted-new-lock" > "$FLAKE_DIR/flake.lock"
      exit 1
    fi
    echo "updated-lock" > "$FLAKE_DIR/flake.lock"
  '';

  testFlakeLockScripts = pkgs.runCommand "test-flake-lock-scripts" { } ''
    set -euo pipefail
    tmp=$(mktemp -d)
    export FLAKE_DIR="$tmp"
    export NIX_BIN="${mockNix}"

    # Seed 6 older backups + initial lock to test pruning to 5
    for d in 2020-01-01 2020-01-02 2020-01-03 2020-01-04 2020-01-05 2020-01-06; do
      echo "old-$d" > "$tmp/flake.lock.bak.$d"
    done
    echo "original-lock" > "$tmp/flake.lock"

    # Successful refresh updates lock and prunes backups to 5
    ${lib.getExe refreshFlakeLock}
    [[ "$(cat "$tmp/flake.lock")" == "updated-lock" ]]
    shopt -s nullglob
    backups=("$tmp"/flake.lock.bak.????-??-??)
    [[ "''${#backups[@]}" -eq 5 ]]
    [[ ! -e "$tmp/flake.lock.bak.2020-01-01" ]]
    [[ ! -e "$tmp/flake.lock.bak.2020-01-02" ]]

    # Failed refresh restores previous lock automatically via ERR trap
    echo "pre-failure-lock" > "$tmp/flake.lock"
    if MOCK_FAIL=1 ${lib.getExe refreshFlakeLock}; then
      echo "Expected refresh-flake-lock to fail" >&2
      exit 1
    fi
    [[ "$(cat "$tmp/flake.lock")" == "pre-failure-lock" ]]

    # Rollback restores the latest backup
    echo "bad-upgraded-lock" > "$tmp/flake.lock"
    ${lib.getExe rollbackFlakeLock}
    [[ "$(cat "$tmp/flake.lock")" == "pre-failure-lock" ]]

    touch $out
  '';
in
{
  system.checks = [ testFlakeLockScripts ];
  nix = {
    registry.nixpkgs.flake = nixpkgs;
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };
    settings = {
      auto-optimise-store = true;
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      min-free = 128 * 1000 * 1000;
      max-free = 1000 * 1000 * 1000;
    };
    daemonCPUSchedPolicy = "idle";
    daemonIOSchedClass = "idle";
    daemonIOSchedPriority = 7;
  };

  system = {
    activationScripts.diff = ''
      if [[ -e /run/current-system ]]; then
        ${pkgs.nix}/bin/nix store diff-closures /run/current-system "$systemConfig"
      fi
    '';
    autoUpgrade = {
      enable = true;
      flake = "/nix/config";
      dates = "Sat, 09:00";
      allowReboot = true;
      flags = [ "-L" ];
    };
  };

  systemd.services = {
    refresh-flake-lock = {
      description = "Refresh flake.lock before system upgrade";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe refreshFlakeLock;
      };
    };

    nixos-upgrade = {
      requires = [ "refresh-flake-lock.service" ];
      after = [ "refresh-flake-lock.service" ];
      unitConfig.OnFailure = [ "rollback-flake-lock.service" ];
    };

    rollback-flake-lock = {
      description = "Roll back flake.lock after a failed system upgrade";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe rollbackFlakeLock;
      };
    };
  };
}
