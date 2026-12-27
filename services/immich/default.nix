{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  # Non-default metrics ports (Immich defaults 8081/8082 would collide with sat-tracker on 8081).
  apiMetricsPort = 5004;
  microservicesMetricsPort = 5005;

  # Backed by GCS Archive via immich-rclone (see ./rclone.nix for lifecycle rules and job hazards).
  cloudDirs = [
    "library"
    "thumbs"
    "encoded-video"
    "profile"
  ];
  cloudMountUnits = map (dir: "${utils.escapeSystemdPath "/var/lib/immich/${dir}"}.mount") cloudDirs;
in
{
  imports = [ ./rclone.nix ];

  services.immich = {
    enable = true;
    host = "127.0.0.1";
    environment = {
      IMMICH_TELEMETRY_INCLUDE = "job,api";
      IMMICH_API_METRICS_PORT = toString apiMetricsPort;
      IMMICH_MICROSERVICES_METRICS_PORT = toString microservicesMetricsPort;
      IMMICH_MACHINE_LEARNING_URL = lib.mkForce "http://127.0.0.1:${config.services.immich.machine-learning.environment.IMMICH_PORT}";
    };
    machine-learning.environment = {
      IMMICH_HOST = lib.mkForce "127.0.0.1";
      MACHINE_LEARNING_MODEL_REVISION = "v2";
    };
  };

  # Pinned to 15 because /var/lib/postgresql/15 on fv2 requires manual pg_upgrade before bumping.
  services.postgresql = {
    package = pkgs.postgresql_15;
    autoRefreshCollation.enable = true;
    ensureUsers = [
      {
        name = "root";
        ensureClauses.superuser = true;
      }
    ];
  };

  services.nginx.virtualHosts."photos.freopen.org" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString config.services.immich.port}/";
      proxyWebsockets = true;
      extraConfig = ''
        client_max_body_size 50000M;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        send_timeout 600s;
      '';
    };
  };

  environment.persistence."/nix/persist".directories = [
    "/var/lib/postgresql"
    {
      directory = "/var/cache/immich";
      user = "immich";
      group = "immich";
      mode = "0700";
    }
    {
      directory = "/var/lib/immich";
      user = "immich";
      group = "immich";
      mode = "0700";
    }
    {
      directory = "/var/lib/redis-immich";
      user = "redis-immich";
      group = "redis-immich";
      mode = "0700";
    }
  ];

  # Explicit mount deps ensure switch-to-configuration stops Immich before mounting
  # and restarts it in a fresh PrivateMounts namespace that sees all bind mounts.
  systemd.services = {
    immich-server = {
      requires = cloudMountUnits;
      after = cloudMountUnits;
    };
    immich-machine-learning = {
      requires = cloudMountUnits;
      after = cloudMountUnits;
    };
  };

  systemd.mounts = builtins.map (dir: {
    where = "/var/lib/immich/${dir}";
    what = "/var/lib/immich-cloud/${dir}";
    type = "none";
    options = "bind,_netdev";
    after = [ "immich-rclone.service" ];
    bindsTo = [ "immich-rclone.service" ];
    requiredBy = [
      "immich-server.service"
      "immich-machine-learning.service"
    ];
    before = [
      "immich-server.service"
      "immich-machine-learning.service"
    ];
  }) cloudDirs;

  services.prometheus.exporters = {
    postgres = {
      enable = true;
      listenAddress = "127.0.0.1";
      runAsLocalSuperUser = true;
    };
    redis = {
      enable = true;
      listenAddress = "127.0.0.1";
      group = "redis-immich";
      extraFlags = [
        "-redis.addr"
        "unix://${config.services.redis.servers.immich.unixSocket}"
      ];
    };
  };

  services.monitoring = {
    metrics = {
      immich_server = apiMetricsPort;
      immich_microservices = microservicesMetricsPort;
      postgres = config.services.prometheus.exporters.postgres.port;
      redis = config.services.prometheus.exporters.redis.port;
    };
    metricKeepRegex = {
      postgres = "up|pg_up|pg_database_size_bytes|pg_stat_database_.*|pg_stat_activity_.*|pg_stat_bgwriter_.*|pg_locks_count|pg_settings_max_connections|pg_postmaster_start_time_seconds";
      redis = "up|redis_up|redis_memory_.*|redis_connected_clients|redis_blocked_clients|redis_commands_processed_total|redis_keyspace_.*|redis_evicted_keys_total|redis_expired_keys_total|redis_db_keys.*|redis_rdb_.*|redis_cpu_.*|redis_uptime_in_seconds";
    };
  };

  services.backup.prepare.immich-db = {
    user = "immich";
    includeStagingDir = true;
    script = ''
      shopt -s nullglob
      latest=""
      for f in /var/lib/immich/backups/*.sql.gz; do
        if [ -z "$latest" ] || [ "$f" -nt "$latest" ]; then
          latest="$f"
        fi
      done
      if [ -z "$latest" ]; then
        echo "ERROR: No Immich database dumps found in /var/lib/immich/backups" >&2
        exit 1
      fi
      ${pkgs.gzip}/bin/gzip -dc -- "$latest" > "$BACKUP_STAGING_DIR/immich-db.sql"
      basename -- "$latest" > "$BACKUP_STAGING_DIR/immich-db.source"
    '';
  };

  networking.allocatedPorts = {
    immich-server = config.services.immich.port;
    immich-ml = lib.toInt config.services.immich.machine-learning.environment.IMMICH_PORT;
    immich-server-metrics = apiMetricsPort;
    immich-microservices-metrics = microservicesMetricsPort;
    prometheus-postgres = config.services.prometheus.exporters.postgres.port;
    prometheus-redis = config.services.prometheus.exporters.redis.port;
  };
}
