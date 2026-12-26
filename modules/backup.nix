{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.services.backup;
  inherit (utils.systemdUtils.unitOptions) unitOption;

  cacheDir = "/var/cache/backup";
  stagingRoot = "/var/lib/backup-staging";

  validNameRegex = "^[A-Za-z0-9._-]+$";
  isValidName = name: builtins.match validNameRegex name != null;

  stagedHooks = lib.filterAttrs (_: hook: hook.includeStagingDir) cfg.prepare;
  hasStaging = stagedHooks != { };

  stagingDirs = lib.mapAttrsToList (name: _: "${stagingRoot}/${name}") stagedHooks;
  allPaths = lib.sort builtins.lessThan (lib.unique (cfg.paths ++ stagingDirs));
  allExcludes = lib.unique cfg.exclude;

  filesFromFile = pkgs.writeText "backup-paths" (lib.concatLines allPaths);
  excludeFile =
    if allExcludes == [ ] then null else pkgs.writeText "backup-excludes" (lib.concatLines allExcludes);

  configFile = pkgs.writeText "backup-config.json" (
    builtins.toJSON {
      password_file = cfg.passwordFile;
      rclone_config_file = cfg.rcloneConfigFile;
      cache_dir = cacheDir;
      files_from = "${filesFromFile}";
      exclude_file = if excludeFile == null then null else "${excludeFile}";
      staging_dirs = lib.sort builtins.lessThan stagingDirs;
      inherit (cfg) destinations initialize;
      extra_backup_args = cfg.extraBackupArgs;
      prune_opts = cfg.pruneOpts;
      check_data_subset = cfg.checkDataSubset;
      user = "backup";
    }
  );

  prepareServiceName = name: "backup-prepare-${name}.service";
  prepareServiceNames = map prepareServiceName (
    lib.sort builtins.lessThan (builtins.attrNames cfg.prepare)
  );

  mkPrepareScript =
    name: hook:
    pkgs.writeShellScript "backup-prepare-${name}" ''
      set -euo pipefail
      ${lib.optionalString hook.includeStagingDir ''
        ${pkgs.findutils}/bin/find "$BACKUP_STAGING_DIR" -mindepth 1 -delete
        cleanup_staging_on_err() {
          ${pkgs.findutils}/bin/find "$BACKUP_STAGING_DIR" -mindepth 1 -delete || true
        }
        trap cleanup_staging_on_err ERR
      ''}
      ${hook.script}
    '';

  mkWrapper =
    name: _:
    pkgs.runCommand "backup-${name}" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; } ''
      mkdir -p $out/bin
      makeWrapper ${config.local.pythonApps.backup-runner.exe} $out/bin/backup-${name} \
        --add-flags "--config" \
        --add-flags ${lib.escapeShellArg "${configFile}"} \
        --add-flags "exec" \
        --add-flags ${lib.escapeShellArg name} \
        --add-flags "--"
    '';

  prepareSubmodule = lib.types.submodule {
    options = {
      user = lib.mkOption {
        type = lib.types.str;
        default = "backup";
        description = "System user to execute the prepare hook as.";
      };
      group = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "System group for the prepare hook. Defaults to the primary group of `user`.";
      };
      includeStagingDir = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Provision an isolated on-disk staging directory (`$BACKUP_STAGING_DIR`),
          automatically include it in the backup paths, and clean its contents after backup completes.
        '';
      };
      script = lib.mkOption {
        type = lib.types.lines;
        description = "Shell commands to run before backups start (executed with `set -euo pipefail`).";
      };
    };
  };
in
{
  options.services.backup = {
    enable = lib.mkEnableOption "unified multi-destination restic + rclone backups";

    passwordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to file containing the shared restic encryption password.";
    };

    rcloneConfigFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to rclone.conf defining remote backends used by `rclone:` destinations.";
    };

    destinations = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        r2 = "rclone:r2-repo:";
        b2 = "rclone:b2-repo:";
      };
      description = "Map of destination names to restic repository URIs.";
    };

    paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Files and directories to include in the unified snapshot.";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Exclude patterns passed to restic via `--exclude-file`.";
    };

    prepare = lib.mkOption {
      type = lib.types.attrsOf prepareSubmodule;
      default = { };
      description = "Named prepare hooks run as dedicated systemd oneshot units before backup.";
    };

    initialize = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Automatically run `restic init` when a destination repository does not yet exist.";
    };

    timerConfig = lib.mkOption {
      type = lib.types.attrsOf unitOption;
      default = {
        OnCalendar = "*-*-* 03:00:00";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
      description = "Systemd timer settings for daily backup runs.";
    };

    maintenanceTimerConfig = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf unitOption);
      default = {
        OnCalendar = "Sun *-*-* 04:30:00";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
      description = "Systemd timer settings for periodic unlock, forget --prune, and check runs. Set to null to disable.";
    };

    pruneOpts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "--keep-daily"
        "7"
        "--keep-weekly"
        "4"
        "--keep-monthly"
        "6"
        "--keep-yearly"
        "1"
      ];
      description = "Retention flags passed to `restic forget --group-by host --prune`.";
    };

    checkDataSubset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "1%";
      description = "Argument to `restic check --read-data-subset=...` during maintenance, or null for metadata-only checks.";
    };

    extraBackupArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional flags appended to `restic backup`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.passwordFile != null;
        message = "services.backup.passwordFile must be set when services.backup.enable = true.";
      }
      {
        assertion = cfg.destinations != { };
        message = "services.backup.destinations must define at least one destination when services.backup.enable = true.";
      }
      {
        assertion = allPaths != [ ];
        message = "services.backup must include at least one path (via paths or prepare.*.includeStagingDir).";
      }
      {
        assertion =
          !(lib.any (lib.hasPrefix "rclone:") (lib.attrValues cfg.destinations))
          || cfg.rcloneConfigFile != null;
        message = "services.backup.rcloneConfigFile must be set when any destination uses an rclone: repository.";
      }
      {
        assertion = lib.all isValidName (builtins.attrNames cfg.destinations);
        message = "services.backup.destinations names must match ${validNameRegex}.";
      }
      {
        assertion = lib.all isValidName (builtins.attrNames cfg.prepare);
        message = "services.backup.prepare names must match ${validNameRegex}.";
      }
    ];

    users.groups.backup = { };
    users.users.backup = {
      isSystemUser = true;
      group = "backup";
      home = cacheDir;
    };

    local.pythonApps.backup-runner = {
      src = ./backup_runner.py;
      runtimeInputs = [
        pkgs.restic
        pkgs.rclone
      ];
      integrationTest = {
        name = "test-backup-runner";
        testFile = ./test_backup_runner.py;
        nativeBuildInputs = [
          pkgs.restic
          pkgs.rclone
          pkgs.sqlite
          pkgs.gzip
        ];
        env = pkg: {
          BACKUP_RUNNER_BIN = lib.getExe pkg;
        };
      };
    };

    systemd.tmpfiles.rules = [
      "d ${cacheDir} 0700 backup backup -"
    ]
    ++ lib.optionals hasStaging (
      [ "d ${stagingRoot} 0711 root root -" ]
      ++ lib.mapAttrsToList (
        name: hook: "d ${stagingRoot}/${name} 0770 ${hook.user} backup -"
      ) stagedHooks
    );

    environment.persistence."/nix/persist".directories = [
      {
        directory = cacheDir;
        user = "backup";
        group = "backup";
        mode = "0700";
      }
    ]
    ++ lib.mapAttrsToList (name: hook: {
      directory = "${stagingRoot}/${name}";
      user = hook.user;
      group = "backup";
      mode = "0770";
    }) stagedHooks;

    systemd.services =
      (lib.mapAttrs' (
        name: hook:
        let
          hookGroup = if hook.group != null then hook.group else config.users.users.${hook.user}.group;
        in
        lib.nameValuePair "backup-prepare-${name}" {
          description = "Prepare backup source: ${name}";
          restartIfChanged = false;
          unitConfig = lib.optionalAttrs hook.includeStagingDir {
            RequiresMountsFor = "${stagingRoot}/${name}";
          };
          environment = lib.optionalAttrs hook.includeStagingDir {
            BACKUP_STAGING_DIR = "${stagingRoot}/${name}";
          };
          serviceConfig = {
            Type = "oneshot";
            User = hook.user;
            Group = hookGroup;
            PrivateTmp = true;
            ExecStart = mkPrepareScript name hook;
          };
        }
      ) cfg.prepare)
      // {
        backup = {
          description = "Run unified restic backups";
          wants = [ "network-online.target" ];
          requires = prepareServiceNames;
          after = [ "network-online.target" ] ++ prepareServiceNames;
          restartIfChanged = false;
          unitConfig.RequiresMountsFor = [ cacheDir ] ++ stagingDirs;
          serviceConfig = {
            Type = "oneshot";
            User = "backup";
            Group = "backup";
            AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
            CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ReadWritePaths = [ cacheDir ] ++ stagingDirs;
            Nice = 10;
            IOSchedulingClass = "idle";
            TimeoutStartSec = "4h";
            ExecStart = "${config.local.pythonApps.backup-runner.exe} --config ${configFile} backup";
          };
        };
      }
      // lib.optionalAttrs (cfg.maintenanceTimerConfig != null) {
        backup-maintenance = {
          description = "Prune and verify unified restic backup repositories";
          wants = [ "network-online.target" ];
          after = [
            "network-online.target"
            "backup.service"
          ];
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            User = "backup";
            Group = "backup";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ReadWritePaths = [ cacheDir ];
            Nice = 10;
            IOSchedulingClass = "idle";
            TimeoutStartSec = "4h";
            ExecStart = "${config.local.pythonApps.backup-runner.exe} --config ${configFile} maintain";
          };
        };
      };

    systemd.timers = {
      backup = {
        wantedBy = [ "timers.target" ];
        inherit (cfg) timerConfig;
      };
    }
    // lib.optionalAttrs (cfg.maintenanceTimerConfig != null) {
      backup-maintenance = {
        wantedBy = [ "timers.target" ];
        timerConfig = cfg.maintenanceTimerConfig;
      };
    };

    environment.systemPackages = lib.mapAttrsToList mkWrapper cfg.destinations;
  };
}
