{
  pkgs,
  agenix,
  impermanence,
  ...
}:
{
  imports = [
    ../modules
    agenix.nixosModules.default
    impermanence.nixosModules.impermanence
    ./shell.nix
    ./pkgs_overlay.nix
  ];
  systemd.tmpfiles.rules = [
    "L+ /etc/nixPath - - - - ${pkgs.path}"
    "d /var/lib/private 0700 root root"
  ];
  nix = {
    nixPath = [ "nixpkgs=/etc/nixPath" ];
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };
    settings = {
      auto-optimise-store = true;
      sandbox = "relaxed";
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      log-lines = 25;
      min-free = 128 * 1000 * 1000;
      max-free = 1000 * 1000 * 1000;
      builders-use-substitutes = true;
      substituters = [
        "https://nix-community.cachix.org"
        "https://numtide.cachix.org"
      ];
      trusted-public-keys = [
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE="
      ];
    };
    daemonCPUSchedPolicy = "idle";
    daemonIOSchedClass = "idle";
    daemonIOSchedPriority = 7;
    extraOptions = ''
      keep-outputs = true
      keep-derivations = true
    '';
  };
  nixpkgs.config.allowUnfree = true;
  networking.firewall.logRefusedConnections = false;
  boot.tmp.cleanOnBoot = true;
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };
  services.dbus.implementation = "broker";
  services.journald.settings.Journal.SystemMaxUse = "1G";
  i18n.defaultLocale = "en_US.UTF-8";
  system = {
    stateVersion = "22.05";
    activationScripts.diff = ''
      if [[ -e /run/current-system ]]; then
        ${pkgs.nix}/bin/nix store diff-closures /run/current-system "$systemConfig"
      fi
    '';
    autoUpgrade = {
      enable = true;
      flake = "/nix/config";
      flags = [
        "-L" # print build logs
      ];
    };
  };
  systemd.services.refresh-flake-lock = {
    description = "Refresh flake.lock before system upgrade";
    path = [
      pkgs.nix
      pkgs.git
    ];

    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = pkgs.writeShellScript "refresh-flake-lock" ''
        set -euo pipefail

        lock=/nix/config/flake.lock
        backup=/nix/config/flake.lock.bak.$(${pkgs.coreutils}/bin/date +%F)

        ${pkgs.coreutils}/bin/cp --preserve=mode,ownership,timestamps "$lock" "$backup"
        trap '${pkgs.coreutils}/bin/cp --preserve=mode,ownership,timestamps "$backup" "$lock"' ERR

        shopt -s nullglob
        backups=(/nix/config/flake.lock.bak.????-??-??)
        if (( ''${#backups[@]} > 5 )); then
          ${pkgs.coreutils}/bin/rm -- "''${backups[@]:0:''${#backups[@]}-5}"
        fi

        ${pkgs.nix}/bin/nix flake update --flake /nix/config
      '';
    };
  };
  systemd.services.nixos-upgrade = {
    requires = [ "refresh-flake-lock.service" ];
    after = [ "refresh-flake-lock.service" ];
    unitConfig.OnFailure = [ "rollback-flake-lock.service" ];
  };
  systemd.services.rollback-flake-lock = {
    description = "Roll back flake.lock after a failed system upgrade";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "rollback-flake-lock" ''
        set -euo pipefail

        lock=/nix/config/flake.lock

        shopt -s nullglob
        backups=(/nix/config/flake.lock.bak.????-??-??)
        if (( ''${#backups[@]} > 0 )); then
          backup="''${backups[-1]}"
          ${pkgs.coreutils}/bin/cp --preserve=mode,ownership,timestamps "$backup" "$lock"
        fi
      '';
    };
  };
}
