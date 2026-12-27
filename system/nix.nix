{
  config,
  lib,
  nixpkgs,
  pkgs,
  ...
}:
let
  flakeDir = "/nix/config";
  flakeLockBin = config.local.pythonApps.flake-lock.exe;
in
{
  local.pythonApps.flake-lock = {
    src = ./flake_lock.py;
    pythonPackages = ps: [
      ps.cyclopts
      ps.plumbum
      ps.pydantic
    ];
    runtimeInputs = [
      pkgs.git
      pkgs.nix
    ];
    settings = {
      flake_dir = flakeDir;
    };
    integrationTest = {
      name = "test-flake-lock-scripts";
      testFile = ./test_flake_lock.py;
      env = pkg: { FLAKE_LOCK_BIN = lib.getExe pkg; };
    };
  };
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
      flake = flakeDir;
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
        ExecStart = "${flakeLockBin} refresh";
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
        ExecStart = "${flakeLockBin} rollback";
      };
    };
  };
}
