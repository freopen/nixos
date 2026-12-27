{
  self,
  pkgs,
  nixpkgs,
  pythonTestEnv,
  treefmtWrapped,
}:
let
  inherit (nixpkgs) lib;
  fv2 = self.nixosConfigurations.fv2.config;

  # Secrets & recipients hygiene
  secretFilesOnDisk = lib.sort builtins.lessThan (
    lib.filter (lib.hasSuffix ".age") (builtins.attrNames (builtins.readDir ../secrets))
  );
  declaredSecretFiles = lib.sort builtins.lessThan (
    lib.unique (map (s: baseNameOf (toString s.file)) (builtins.attrValues fv2.age.secrets))
  );
  recipientLines = lib.filter (l: l != "") (
    lib.splitString "\n" (builtins.readFile ../secrets/recipients)
  );
  expectedRootKeys = lib.filter (l: !(lib.hasSuffix " root@fv2" l)) recipientLines;

  # Isolated module unit test evaluations
  evalTestSystem =
    extraModules:
    (nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        (
          { ... }:
          {
            imports = [
              self.inputs.agenix.nixosModules.default
              self.inputs.impermanence.nixosModules.impermanence
              ../modules
            ];
            fileSystems."/" = {
              device = "none";
              fsType = "tmpfs";
            };
            boot.loader.grub.device = "nodev";
            networking.hostName = "test-host";
            system.stateVersion = "22.05";
          }
        )
      ]
      ++ extraModules;
    }).config;

  failedPortAssertionsOf =
    cfg:
    builtins.filter (
      a: !a.assertion && lib.hasInfix "networking.allocatedPorts" a.message
    ) cfg.assertions;

  portsCollisionCfg = evalTestSystem [
    {
      networking.allocatedPorts = {
        svc-a = 8080;
        svc-b = 8080;
      };
    }
  ];

  portsUnregisteredCfg = evalTestSystem [
    {
      services.webhooks.hooks.unregistered = "http://127.0.0.1:9999/";
    }
  ];

  portsNonCanonicalLoopbackCfg = evalTestSystem [
    {
      networking.allocatedPorts.local-hook = 9998;
      services.webhooks.hooks.local-hook = "http://localhost:9998/";
      services.nginx.virtualHosts."example.test".locations."/".proxyPass = "http://[::1]:9998/";
    }
  ];

  rootlessTestCfg = evalTestSystem [
    {
      services.rootlessContainers = {
        plain-app = {
          image = "example.com/plain:latest";
          ports = [ "127.0.0.1:9001:80" ];
        };
        distroless-app = {
          image = "example.com/distroless:latest";
          containerUid = 65532;
          ports = [ "127.0.0.1:9002:8080" ];
        };
      };
    }
  ];

  webhooksDisabledCfg = evalTestSystem [ { } ];
  webhooksEnabledCfg = evalTestSystem [
    {
      networking.allocatedPorts.demo = 9000;
      services.webhooks.hooks.demo = "http://127.0.0.1:9000/";
    }
  ];

  monitoringTestCfg = evalTestSystem [
    {
      networking.allocatedPorts.my-svc = 9999;
      services.monitoring = {
        enable = true;
        metrics."my-svc.v1" = 9999;
        mountpoints = [ "/var/lib/extra-mount" ];
      };
    }
  ];

  pgCollationDisabledCfg = evalTestSystem [
    {
      services.postgresql = {
        enable = true;
        package = pkgs.postgresql_15;
      };
    }
  ];

  pgCollationEnabledCfg = evalTestSystem [
    {
      services.postgresql = {
        enable = true;
        package = pkgs.postgresql_15;
        autoRefreshCollation.enable = true;
      };
    }
  ];

  backupDisabledCfg = evalTestSystem [ { } ];

  backupEnabledCfg = evalTestSystem [
    {
      users.groups.immich = { };
      users.users.immich = {
        isSystemUser = true;
        group = "immich";
      };
      users.groups.ghost = { };
      users.users.ghost = {
        isSystemUser = true;
        group = "ghost";
      };
      services.backup = {
        enable = true;
        passwordFile = "/run/agenix/backup-password";
        rcloneConfigFile = "/run/agenix/backup-rclone";
        destinations = {
          r2 = "rclone:r2-repo:";
          b2 = "rclone:b2-repo:";
        };
        paths = [
          "/var/lib/fishnet/.fishnet-stats"
          "/var/lib/ghost/content"
        ];
        exclude = [ "/var/lib/ghost/content/data/ghost.db" ];
        prepare = {
          ghost = {
            user = "ghost";
            script = "true";
          };
          immich-db = {
            user = "immich";
            includeStagingDir = true;
            script = "true";
          };
        };
      };
    }
  ];

  backupInvalidCfg = evalTestSystem [
    {
      services.backup = {
        enable = true;
        destinations."bad/name" = "rclone:r2-repo:";
      };
    }
  ];

  pythonAppsTestCfg = evalTestSystem [
    {
      local.pythonApps = {
        plain = {
          src = ../system/flake_lock.py;
        };
        flake-lock = {
          src = ../system/flake_lock.py;
          pythonPackages = ps: [
            ps.cyclopts
            ps.plumbum
            ps.pydantic
          ];
          settings = {
            flake_dir = "/nix/config";
          };
        };
        tested = {
          src = ../modules/mail_to_webhook.py;
          pythonPackages = ps: [
            ps.httpx
            ps.pydantic
          ];
          integrationTest = {
            name = "test-python-apps-sample";
            testFile = ../modules/test_mail_to_webhook.py;
            env = pkg: { MAIL_TO_WEBHOOK_BIN = lib.getExe pkg; };
          };
        };
      };
    }
  ];

  assertions = [
    {
      name = "fv2 evaluates cleanly without unfree packages and with all NixOS assertions passing";
      ok =
        !(fv2.nixpkgs.config.allowUnfree or false) && builtins.isString fv2.system.build.toplevel.drvPath;
      detail = "allowUnfree must be false and toplevel drvPath must evaluate";
    }
    {
      name = "all secrets on disk are referenced and all referenced secrets exist";
      ok = secretFilesOnDisk == declaredSecretFiles;
      detail = "onDisk=${builtins.toJSON secretFilesOnDisk} declared=${builtins.toJSON declaredSecretFiles}";
    }
    {
      name = "root authorizedKeys match secrets/recipients minus host key";
      ok =
        fv2.users.users.root.openssh.authorizedKeys.keys == expectedRootKeys
        && expectedRootKeys != [ ]
        && !(lib.any (lib.hasSuffix " root@fv2") fv2.users.users.root.openssh.authorizedKeys.keys);
      detail = "root keys did not match secrets/recipients";
    }
    {
      name = "ports module detects duplicate port allocations";
      ok = lib.any (a: lib.hasInfix "Port collision" a.message) (
        failedPortAssertionsOf portsCollisionCfg
      );
      detail = "ports module failed to flag colliding ports";
    }
    {
      name = "ports module detects unregistered loopback targets";
      ok = lib.any (a: lib.hasInfix "missing from networking.allocatedPorts" a.message) (
        failedPortAssertionsOf portsUnregisteredCfg
      );
      detail = "ports module failed to flag unregistered webhook target port";
    }
    {
      name = "ports module rejects non-canonical loopback addresses (localhost and [::1])";
      ok = lib.any (
        a:
        !a.assertion
        && lib.hasInfix "Non-canonical loopback addresses" a.message
        && lib.hasInfix "http://localhost:9998/" a.message
        && lib.hasInfix "http://[::1]:9998/" a.message
      ) portsNonCanonicalLoopbackCfg.assertions;
      detail = "ports module failed to reject localhost and [::1] loopback URLs";
    }
    {
      name = "immich server and machine-learning bind and talk over 127.0.0.1";
      ok =
        fv2.systemd.services.immich-server.environment.IMMICH_HOST == "127.0.0.1"
        &&
          fv2.systemd.services.immich-server.environment.IMMICH_MACHINE_LEARNING_URL
          == "http://127.0.0.1:3003"
        && fv2.systemd.services.immich-machine-learning.environment.IMMICH_HOST == "127.0.0.1";
      detail = "immich services must use 127.0.0.1 instead of localhost";
    }
    {
      name = "immich cloud mounts cover library, thumbs, encoded-video, and profile";
      ok =
        let
          allMounts = [
            "var-lib-immich-library.mount"
            "var-lib-immich-thumbs.mount"
            "var-lib-immich-encoded\\x2dvideo.mount"
            "var-lib-immich-profile.mount"
          ];
          mountWheres = map (m: m.where) fv2.systemd.mounts;
          nftContent = fv2.networking.nftables.tables.ratelimit.content;
          rclonePost = fv2.systemd.services.immich-rclone.serviceConfig.ExecStartPost;
        in
        builtins.all (d: builtins.elem "/var/lib/immich/${d}" mountWheres) [
          "library"
          "thumbs"
          "encoded-video"
          "profile"
        ]
        && builtins.all (u: builtins.elem u fv2.systemd.services.immich-server.requires) allMounts
        && builtins.all (u: builtins.elem u fv2.systemd.services.immich-server.after) allMounts
        && builtins.all (u: builtins.elem u fv2.systemd.services.immich-machine-learning.requires) allMounts
        && builtins.all (u: builtins.elem u fv2.systemd.services.immich-machine-learning.after) allMounts
        && lib.hasInfix ''log prefix "nft-immich-ratelimit: "'' nftContent
        && lib.hasInfix "limit rate 1/minute burst 1 packets" nftContent
        && lib.hasInfix "vfs/refresh recursive=true _async=true" rclonePost
        && !(lib.hasInfix "dir=thumbs" rclonePost);
      detail = "immich cloud mounts, mount deps, rclone vfs/refresh, or nftables logging invariants failed";
    }
    {
      name = "rootless-container configures podman, ports, userns keep-id, and unitConfig StartLimit";
      ok =
        rootlessTestCfg.virtualisation.podman.enable
        && rootlessTestCfg.virtualisation.podman.autoPrune.enable
        && rootlessTestCfg.networking.allocatedPorts.plain-app == 9001
        && rootlessTestCfg.networking.allocatedPorts.distroless-app == 9002
        && rootlessTestCfg.users.users.plain-app.linger
        && rootlessTestCfg.users.users.plain-app.autoSubUidGidRange
        && builtins.elem "--userns=keep-id" rootlessTestCfg.virtualisation.oci-containers.containers.plain-app.extraOptions
        && builtins.elem "--userns=keep-id:uid=65532,gid=65532" rootlessTestCfg.virtualisation.oci-containers.containers.distroless-app.extraOptions
        && rootlessTestCfg.systemd.services.podman-plain-app.unitConfig.StartLimitBurst == 3
        && rootlessTestCfg.systemd.services.podman-plain-app.unitConfig.StartLimitIntervalSec == 3600
        && !(rootlessTestCfg.systemd.services.podman-plain-app.serviceConfig ? StartLimitBurst);
      detail = "rootless-container module assertions failed";
    }
    {
      name = "webhooks module is inactive when no hooks are defined";
      ok =
        !webhooksDisabledCfg.services.opensmtpd.enable
        && !(webhooksDisabledCfg.services.nginx.virtualHosts ? "hooks.freopen.org");
      detail = "webhooks should stay disabled when hooks = {}";
    }
    {
      name = "webhooks module wires nginx map, opensmtpd, and firewall when hooks exist";
      ok =
        webhooksEnabledCfg.services.opensmtpd.enable
        && builtins.elem 25 webhooksEnabledCfg.networking.firewall.allowedTCPPorts
        && failedPortAssertionsOf webhooksEnabledCfg == [ ]
        && webhooksEnabledCfg.services.nginx.virtualHosts ? "hooks.freopen.org"
        && webhooksEnabledCfg.services.nginx.virtualHosts."hooks.freopen.org".locations."/".return == "404"
        && lib.hasInfix ''"demo" "http://127.0.0.1:9000/";'' webhooksEnabledCfg.services.nginx.commonHttpConfig;
      detail = "webhooks module failed to wire nginx/opensmtpd";
    }
    {
      name = "monitoring module configures upstream services.alloy, journald relabel_rules, and sanitizes scrape labels";
      ok =
        monitoringTestCfg.services.alloy.enable
        && monitoringTestCfg.services.cadvisor.enable
        && monitoringTestCfg.services.cadvisor.listenAddress == "127.0.0.1"
        && monitoringTestCfg.systemd.settings.Manager.DefaultIOAccounting
        && failedPortAssertionsOf monitoringTestCfg == [ ]
        &&
          lib.hasInfix "relabel_rules = loki.relabel.journald.rules"
            monitoringTestCfg.environment.etc."alloy/base.alloy".text
        && lib.hasInfix "format_as_json = false" monitoringTestCfg.environment.etc."alloy/base.alloy".text
        && !(lib.hasInfix "tracing {" monitoringTestCfg.environment.etc."alloy/base.alloy".text)
        &&
          lib.hasInfix ''regex = "^(/|/var/lib/extra-mount)$"''
            monitoringTestCfg.environment.etc."alloy/base.alloy".text
        &&
          lib.hasInfix ''target_label = "unit"''
            monitoringTestCfg.environment.etc."alloy/metrics.alloy".text
        &&
          lib.hasInfix ''prometheus.scrape "my_svc_v1"''
            monitoringTestCfg.environment.etc."alloy/metrics.alloy".text
        &&
          lib.hasInfix ''job_name = "my-svc.v1"''
            monitoringTestCfg.environment.etc."alloy/metrics.alloy".text
        &&
          lib.hasInfix ''"__address__" = "127.0.0.1:9999"''
            monitoringTestCfg.environment.etc."alloy/metrics.alloy".text;
      detail = "monitoring module assertions failed";
    }
    {
      name = "fv2 monitoring exporters are enabled on 127.0.0.1 and nginxlog whitelists public vhosts";
      ok =
        let
          exporters = fv2.services.prometheus.exporters;
          nginxlogNs = builtins.head exporters.nginxlog.settings.namespaces;
          vhostRelabel = builtins.head nginxlogNs.relabel_configs;
        in
        exporters.postgres.enable
        && exporters.postgres.listenAddress == "127.0.0.1"
        && exporters.postgres.runAsLocalSuperUser
        && exporters.redis.enable
        && exporters.redis.listenAddress == "127.0.0.1"
        && fv2.services.cadvisor.enable
        && fv2.services.cadvisor.listenAddress == "127.0.0.1"
        && exporters.node-cert.enable
        && exporters.node-cert.listenAddress == "127.0.0.1"
        && vhostRelabel.target_label == "vhost"
        && !(builtins.elem "localhost" vhostRelabel.whitelist)
        && !(builtins.elem "_" vhostRelabel.whitelist)
        && builtins.elem "freopen.org" vhostRelabel.whitelist
        && builtins.elem "photos.freopen.org" vhostRelabel.whitelist
        && builtins.elem "ayrlin.freopen.org" vhostRelabel.whitelist
        && builtins.elem "hooks.freopen.org" vhostRelabel.whitelist
        && fv2.services.immich.environment.IMMICH_TELEMETRY_INCLUDE == "job,api";
      detail = "fv2 monitoring exporter invariants failed";
    }
    {
      name = "fv2 nginx rejects unknown hosts by default and extracts real IP from Xray PROXY protocol";
      ok =
        fv2.services.nginx.virtualHosts."_".default
        && fv2.services.nginx.virtualHosts."_".rejectSSL
        && fv2.services.nginx.virtualHosts."_".locations."/".return == "444"
        && lib.hasInfix "set_real_ip_from 127.0.0.1;" fv2.services.nginx.commonHttpConfig
        && lib.hasInfix "real_ip_header proxy_protocol;" fv2.services.nginx.commonHttpConfig;
      detail = "fv2 nginx default catch-all vhost or PROXY protocol real_ip_header invariant failed";
    }
    {
      name = "postgresql-collation module is inactive by default";
      ok = !(pgCollationDisabledCfg.systemd.services ? postgresql-collation-refresh);
      detail = "postgresql-collation-refresh.service should not be created when disabled";
    }
    {
      name = "postgresql-collation module wires ordering, restart triggers, and least-privilege user";
      ok =
        let
          svc = pgCollationEnabledCfg.systemd.services.postgresql-collation-refresh;
        in
        builtins.elem "postgresql.service" svc.requires
        && builtins.elem "postgresql-setup.service" svc.requires
        && builtins.elem "postgresql.service" svc.after
        && builtins.elem "postgresql-setup.service" svc.after
        && builtins.elem "postgresql.target" svc.before
        && builtins.elem "postgresql.target" svc.requiredBy
        && builtins.elem pgCollationEnabledCfg.services.postgresql.finalPackage svc.restartTriggers
        && svc.serviceConfig.Type == "oneshot"
        && svc.serviceConfig.RemainAfterExit
        && svc.serviceConfig.User == "postgres"
        && svc.serviceConfig.Group == "postgres";
      detail = "postgresql-collation module systemd wiring assertions failed";
    }
    {
      name = "backup module is inactive by default";
      ok =
        !(backupDisabledCfg.systemd.services ? backup)
        && !(backupDisabledCfg.systemd.services ? backup-maintenance)
        && !(backupDisabledCfg.systemd.timers ? backup);
      detail = "backup units should not be created when services.backup.enable = false";
    }
    {
      name = "backup module configures unprivileged backup user, prepare units, hardening, persistence, and wrappers";
      ok =
        let
          svc = backupEnabledCfg.systemd.services.backup;
          maint = backupEnabledCfg.systemd.services.backup-maintenance;
          prepImmich = backupEnabledCfg.systemd.services."backup-prepare-immich-db";
          prepGhost = backupEnabledCfg.systemd.services."backup-prepare-ghost";
          pkgNames = map (p: p.name or "") backupEnabledCfg.environment.systemPackages;
          persistDirs = map (
            d: if builtins.isString d then d else d.directory
          ) backupEnabledCfg.environment.persistence."/nix/persist".directories;
        in
        backupEnabledCfg.users.users.backup.isSystemUser
        && svc.serviceConfig.User == "backup"
        && svc.serviceConfig.Group == "backup"
        && svc.serviceConfig.AmbientCapabilities == [ "CAP_DAC_READ_SEARCH" ]
        && svc.serviceConfig.ProtectSystem == "strict"
        && svc.serviceConfig.ProtectHome == "read-only"
        && svc.serviceConfig.NoNewPrivileges
        && builtins.elem "backup-prepare-ghost.service" svc.requires
        && builtins.elem "backup-prepare-immich-db.service" svc.requires
        && maint.serviceConfig.User == "backup"
        && maint.serviceConfig.CapabilityBoundingSet == ""
        && maint.serviceConfig.ProtectHome
        && builtins.elem "backup.service" maint.after
        && prepImmich.serviceConfig.User == "immich"
        && prepImmich.serviceConfig.Group == "immich"
        && prepImmich.environment.BACKUP_STAGING_DIR == "/var/lib/backup-staging/immich-db"
        && prepImmich.unitConfig.RequiresMountsFor == "/var/lib/backup-staging/immich-db"
        && prepGhost.serviceConfig.User == "ghost"
        && prepGhost.serviceConfig.Group == "ghost"
        && (backupEnabledCfg.systemd.timers ? backup)
        && (backupEnabledCfg.systemd.timers ? backup-maintenance)
        && builtins.elem "backup-r2" pkgNames
        && builtins.elem "backup-b2" pkgNames
        && builtins.elem "/var/cache/backup" persistDirs
        && builtins.elem "/var/lib/backup-staging/immich-db" persistDirs
        && !(builtins.elem "/var/lib/backup-staging" persistDirs)
        && builtins.elem backupEnabledCfg.local.pythonApps.backup-runner.package.tests.integration backupEnabledCfg.system.checks;
      detail = "backup module wiring assertions failed";
    }
    {
      name = "backup module rejects missing passwordFile, rcloneConfigFile, paths, and invalid destination names";
      ok =
        let
          failedMsgs = map (a: a.message) (builtins.filter (a: !a.assertion) backupInvalidCfg.assertions);
        in
        lib.any (lib.hasInfix "passwordFile must be set") failedMsgs
        && lib.any (lib.hasInfix "rcloneConfigFile must be set") failedMsgs
        && lib.any (lib.hasInfix "must include at least one path") failedMsgs
        && lib.any (lib.hasInfix "destinations names must match") failedMsgs;
      detail = "backup module failed to reject invalid configuration";
    }
    {
      name = "fv2 unified backup covers Ghost, Immich DB, and Fishnet via r2 and b2";
      ok =
        fv2.services.backup.enable
        && fv2.services.restic.backups == { }
        &&
          fv2.services.backup.destinations == {
            r2 = "rclone:r2-repo:";
            b2 = "rclone:b2-repo:";
          }
        && builtins.elem "/var/lib/ghost/content" fv2.services.backup.paths
        && builtins.elem "/var/lib/fishnet/.fishnet-stats" fv2.services.backup.paths
        && (fv2.services.backup.prepare ? ghost)
        && (fv2.services.backup.prepare ? immich-db)
        && fv2.services.backup.prepare.immich-db.includeStagingDir
        && fv2.age.secrets.backup-password.owner == "backup"
        && fv2.age.secrets.backup-rclone.owner == "backup";
      detail = "fv2 backup configuration invariants failed";
    }
    {
      name = "python-apps module builds packages and auto-registers settings and integration tests in system.checks";
      ok =
        lib.isDerivation pythonAppsTestCfg.local.pythonApps.plain.package
        && lib.isDerivation pythonAppsTestCfg.local.pythonApps.flake-lock.package
        && lib.isDerivation pythonAppsTestCfg.local.pythonApps.tested.package
        && lib.hasSuffix "/bin/tested" pythonAppsTestCfg.local.pythonApps.tested.exe
        && lib.isDerivation pythonAppsTestCfg.local.pythonApps.flake-lock.package.settingsFile
        && pythonAppsTestCfg.local.pythonApps.flake-lock.package.settingsEnvVar == "FLAKE_LOCK_SETTINGS"
        && builtins.elem pythonAppsTestCfg.local.pythonApps.flake-lock.package.tests.settings pythonAppsTestCfg.system.checks
        && builtins.elem pythonAppsTestCfg.local.pythonApps.tested.package.tests.integration pythonAppsTestCfg.system.checks
        && !(pythonAppsTestCfg.local.pythonApps.plain.package ? tests)
        && !(pythonAppsTestCfg.local.pythonApps.plain.package ? settingsFile);
      detail = "python-apps module failed to build packages or auto-register settings/integration tests";
    }
    {
      name = "fv2 registers settings validation checks for all configured pythonApps and installs nix-diff";
      ok =
        let
          appNames = [
            "backup-runner"
            "flake-lock"
            "mail-to-webhook"
            "postgresql-refresh-collation"
          ];
          sysPkgNames = map (p: p.pname or p.name or "") fv2.environment.systemPackages;
        in
        builtins.all (
          n: builtins.elem fv2.local.pythonApps.${n}.package.tests.settings fv2.system.checks
        ) appNames
        && builtins.elem "nix-diff" sysPkgNames;
      detail = "fv2 missing pythonApps settings checks in system.checks or nix-diff in systemPackages";
    }
  ];

  failedAssertions = builtins.filter (a: !a.ok) assertions;
  assertionReport = lib.concatMapStringsSep "\n" (
    a: "FAIL: ${a.name} (${a.detail})"
  ) failedAssertions;
in
{
  eval-invariants =
    if failedAssertions != [ ] then
      throw "Nix evaluation invariant tests failed:\n${assertionReport}"
    else
      pkgs.runCommand "eval-invariants" { } ''
        echo "All ${toString (builtins.length assertions)} evaluation invariants passed."
        touch $out
      '';

  # Run all NixOS system.checks (alloy validate, sshd, postgresql, wrappers, and co-located module/service tests).
  system-checks =
    pkgs.runCommand "fv2-system-checks"
      {
        buildInputs = fv2.system.checks;
      }
      ''
        echo "Verified ${toString (builtins.length fv2.system.checks)} NixOS system checks."
        touch $out
      '';

  python-lint =
    pkgs.runCommand "python-lint"
      {
        nativeBuildInputs = [ pkgs.ruff ];
      }
      ''
        ruff check --no-cache --config ${self}/pyproject.toml ${self}
        touch $out
      '';

  python-typecheck =
    pkgs.runCommand "python-typecheck"
      {
        nativeBuildInputs = [
          pkgs.basedpyright
          pythonTestEnv
        ];
      }
      ''
        basedpyright --project ${self}/pyproject.toml --pythonpath ${pythonTestEnv}/bin/python
        touch $out
      '';

  python-unit-tests =
    pkgs.runCommand "python-unit-tests"
      {
        nativeBuildInputs = [
          pythonTestEnv
          pkgs.openssl
        ];
      }
      ''
        pytest -p no:cacheprovider -c ${self}/pyproject.toml -m "not integration" ${self}
        touch $out
      '';

  formatting =
    pkgs.runCommand "formatting-check"
      {
        nativeBuildInputs = [ treefmtWrapped ];
        RUFF_NO_CACHE = "true";
      }
      ''
        treefmt --config-file ${self}/treefmt.toml --tree-root ${self} --no-cache --ci
        touch $out
      '';
}
