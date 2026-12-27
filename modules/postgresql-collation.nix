{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.postgresql;
  collationCfg = cfg.autoRefreshCollation;
in
{
  options.services.postgresql.autoRefreshCollation = {
    enable = lib.mkEnableOption "automatic reindexing and collation version refresh on PostgreSQL collation mismatch";

    lockTimeout = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "PostgreSQL lock_timeout applied while running REINDEX DATABASE.";
    };

    timeoutStartSec = lib.mkOption {
      type = lib.types.int;
      default = 3600;
      description = "Systemd TimeoutStartSec (in seconds) for postgresql-collation-refresh.service.";
    };
  };

  config = lib.mkIf collationCfg.enable {
    assertions = [
      {
        assertion = cfg.enable;
        message = "services.postgresql.autoRefreshCollation.enable requires services.postgresql.enable = true.";
      }
      {
        assertion = lib.versionAtLeast cfg.package.version "15.0";
        message = "services.postgresql.autoRefreshCollation requires PostgreSQL >= 15.0 (found ${cfg.package.version}).";
      }
    ];

    local.pythonApps.postgresql-refresh-collation = {
      src = ./postgresql_collation.py;
      pythonPackages = ps: [
        ps.cyclopts
        ps.psycopg
        ps.pydantic
      ];
      settings = {
        pgdata = cfg.dataDir;
        lock_timeout = collationCfg.lockTimeout;
      };
      integrationTest = {
        name = "test-postgresql-collation-refresh";
        testFile = ./test_postgresql_collation.py;
        nativeBuildInputs = [ cfg.finalPackage ];
        nativeOnly = true;
        env = pkg: {
          LOCALE_ARCHIVE = "${pkgs.glibcLocalesUtf8}/lib/locale/locale-archive";
          PG_REFRESH_BIN = lib.getExe pkg;
          PG_PACKAGE_DIR = "${cfg.finalPackage}";
        };
      };
    };

    systemd.services.postgresql-collation-refresh = {
      description = "Reindex and refresh PostgreSQL collations on version mismatch";

      requires = [
        "postgresql.service"
        "postgresql-setup.service"
      ];
      after = [
        "postgresql.service"
        "postgresql-setup.service"
      ];
      before = [ "postgresql.target" ];
      requiredBy = [ "postgresql.target" ];
      restartTriggers = [ cfg.finalPackage ];

      environment = {
        # libpq/psycopg reads PGPORT directly; pgdata and lock_timeout come via NIX_SCRIPT_SETTINGS.
        PGPORT = toString cfg.settings.port;
      };

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.superUser;
        Group = cfg.superUser;
        TimeoutStartSec = collationCfg.timeoutStartSec;
        ExecStart = config.local.pythonApps.postgresql-refresh-collation.exe;
      };
    };
  };
}
