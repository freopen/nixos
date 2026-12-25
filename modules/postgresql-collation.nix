{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.postgresql;
  collationCfg = cfg.autoRefreshCollation;

  refreshScript = pkgs.writeShellApplication {
    name = "postgresql-refresh-collation";
    runtimeInputs = [
      cfg.finalPackage
      pkgs.coreutils
    ];
    text = ''
      default_lock_timeout=${lib.escapeShellArg collationCfg.lockTimeout}
      lock_timeout="''${LOCK_TIMEOUT:-$default_lock_timeout}"

      if [[ -n "''${PGDATA:-}" && -f "$PGDATA/standby.signal" ]]; then
        echo "Skipping collation refresh: PostgreSQL is in standby mode ($PGDATA/standby.signal exists)."
        exit 0
      fi

      in_recovery="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT pg_is_in_recovery();")"
      if [[ "$in_recovery" == "t" ]]; then
        echo "Skipping collation refresh: PostgreSQL is in recovery mode."
        exit 0
      fi

      query_databases() {
        psql -X -At -F $'\x1f' -v ON_ERROR_STOP=1 -d postgres -c "
          SELECT datname,
                 COALESCE(datcollversion, '''),
                 COALESCE(pg_database_collation_actual_version(oid), ''')
          FROM pg_database
          WHERE datallowconn
            AND datname <> 'template0'
          ORDER BY CASE datname WHEN 'template1' THEN 0 WHEN 'postgres' THEN 1 ELSE 2 END, datname;
        "
      }

      query_mismatched_used_collations() {
        local db="$1"
        psql -X -At -F $'\x1f' -v ON_ERROR_STOP=1 -d "$db" -c "
          SELECT DISTINCT
                 format('%I.%I', n.nspname, c.collname),
                 c.collversion,
                 COALESCE(pg_collation_actual_version(c.oid), ''')
          FROM pg_depend d
          JOIN pg_collation c
            ON d.refclassid = 'pg_collation'::regclass
           AND d.refobjid = c.oid
          JOIN pg_namespace n ON n.oid = c.collnamespace
          WHERE c.collversion IS NOT NULL
            AND c.collversion IS DISTINCT FROM pg_collation_actual_version(c.oid)
          ORDER BY 1;
        "
      }

      refreshed_any=0
      databases="$(query_databases)"

      while IFS=$'\x1f' read -r db recorded actual; do
        [[ -z "$db" ]] && continue

        db_mismatch=0
        if [[ -n "$recorded" && "$recorded" != "$actual" ]]; then
          if [[ -z "$actual" ]]; then
            echo "ERROR: database \"$db\" has recorded collation version \"$recorded\" but OS reports NULL (missing locale?)." >&2
            exit 1
          fi
          db_mismatch=1
        fi

        coll_mismatches="$(query_mismatched_used_collations "$db")"
        if [[ -n "$coll_mismatches" ]]; then
          while IFS=$'\x1f' read -r coll coll_recorded coll_actual; do
            [[ -z "$coll" ]] && continue
            if [[ -z "$coll_actual" ]]; then
              echo "ERROR: collation $coll in database \"$db\" has recorded version \"$coll_recorded\" but OS reports NULL (missing locale?)." >&2
              exit 1
            fi
          done <<< "$coll_mismatches"
        fi

        if [[ "$db_mismatch" -eq 0 && -z "$coll_mismatches" ]]; then
          continue
        fi

        refreshed_any=1
        if [[ "$db_mismatch" -eq 1 ]]; then
          echo "Collation mismatch in database \"$db\": recorded=$recorded actual=$actual"
        fi
        if [[ -n "$coll_mismatches" ]]; then
          while IFS=$'\x1f' read -r coll coll_recorded coll_actual; do
            [[ -z "$coll" ]] && continue
            echo "Used collation mismatch in database \"$db\": $coll recorded=$coll_recorded actual=$coll_actual"
          done <<< "$coll_mismatches"
        fi

        echo "Reindexing database \"$db\" (lock_timeout=$lock_timeout)..."
        psql -X -v ON_ERROR_STOP=1 -v db="$db" -v lock_timeout="$lock_timeout" -d "$db" <<'SQL'
          SELECT set_config('lock_timeout', :'lock_timeout', false);
          SELECT set_config('statement_timeout', '0', false);
          SELECT set_config('client_connection_check_interval', '1s', false);
          REINDEX DATABASE :"db";
      SQL

        if [[ "$db_mismatch" -eq 1 ]]; then
          echo "Refreshing database collation version for \"$db\"..."
          psql -X -v ON_ERROR_STOP=1 -v db="$db" -d "$db" <<'SQL'
            ALTER DATABASE :"db" REFRESH COLLATION VERSION;
      SQL
        fi

        if [[ -n "$coll_mismatches" ]]; then
          echo "Refreshing used collation versions in \"$db\"..."
          psql -X -v ON_ERROR_STOP=1 -d "$db" <<'SQL'
            SELECT format('ALTER COLLATION %I.%I REFRESH VERSION;', n.nspname, c.collname)
            FROM (
              SELECT DISTINCT c.oid, c.collnamespace, c.collname
              FROM pg_depend d
              JOIN pg_collation c
                ON d.refclassid = 'pg_collation'::regclass
               AND d.refobjid = c.oid
              WHERE c.collversion IS NOT NULL
                AND c.collversion IS DISTINCT FROM pg_collation_actual_version(c.oid)
            ) AS c
            JOIN pg_namespace n ON n.oid = c.collnamespace
            ORDER BY 1
            \gexec
      SQL
        fi
      done <<< "$databases"

      if [[ "$refreshed_any" -eq 0 ]]; then
        echo "All PostgreSQL database and used collation versions are up to date."
        exit 0
      fi

      # Post-refresh verification: ensure no mismatches remain.
      databases="$(query_databases)"
      while IFS=$'\x1f' read -r db recorded actual; do
        [[ -z "$db" ]] && continue
        if [[ -n "$recorded" && "$recorded" != "$actual" ]]; then
          echo "ERROR: database \"$db\" still has collation mismatch after refresh (recorded=$recorded actual=$actual)." >&2
          exit 1
        fi
        remaining="$(query_mismatched_used_collations "$db")"
        if [[ -n "$remaining" ]]; then
          echo "ERROR: database \"$db\" still has mismatched used collations after refresh:" >&2
          echo "$remaining" >&2
          exit 1
        fi
      done <<< "$databases"

      echo "Successfully reindexed and refreshed PostgreSQL collation versions."
    '';
  };

  testPostgresqlCollationRefresh =
    pkgs.runCommand "test-postgresql-collation-refresh"
      {
        LOCALE_ARCHIVE = "${pkgs.glibcLocalesUtf8}/lib/locale/locale-archive";
        nativeBuildInputs = [
          cfg.finalPackage
          pkgs.coreutils
        ];
      }
      ''
        set -euo pipefail

        tmp="$(mktemp -d /tmp/pgcolltest.XXXXXX)"
        pgdata="$tmp/data"
        sockdir="$tmp/sock"
        mkdir -p "$sockdir"

        cleanup() {
          local rc=$?
          if [[ "$rc" -ne 0 && -f "$tmp/pg.log" ]]; then
            echo "--- PostgreSQL server log ---" >&2
            cat "$tmp/pg.log" >&2
          fi
          if [[ -f "$pgdata/postmaster.pid" ]]; then
            pg_ctl -D "$pgdata" -m immediate stop >/dev/null 2>&1 || true
          fi
          rm -rf "$tmp"
        }
        trap cleanup EXIT

        initdb -D "$pgdata" -U postgres --encoding=UTF8 --locale=en_US.UTF-8 >/dev/null

        pg_opts="-k $sockdir -h ''' -c shared_preload_libraries='''"
        if [[ -f "${cfg.finalPackage}/lib/vchord.so" ]]; then
          pg_opts="-k $sockdir -h ''' -c shared_preload_libraries=vchord.so"
        fi

        pg_ctl -D "$pgdata" -l "$tmp/pg.log" -o "$pg_opts" start

        export PGHOST="$sockdir"
        export PGUSER="postgres"
        export PGDATA="$pgdata"

        # Confirm en_US.UTF-8 records a non-null glibc collation version on this platform.
        actual_ver="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT pg_database_collation_actual_version(oid) FROM pg_database WHERE datname = 'postgres';")"
        echo "Detected actual_ver='$actual_ver'"
        [[ -n "$actual_ver" ]]

        # Create an application database with text B-tree index, explicit collation, and (if available) VectorChord index.
        psql -X -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE immich;"
        psql -X -v ON_ERROR_STOP=1 -d immich <<'SQL'
          CREATE TABLE items (id int PRIMARY KEY, name text NOT NULL);
          CREATE INDEX items_name_idx ON items (name);
          INSERT INTO items VALUES (1, 'alpha'), (2, 'beta'), (3, 'gamma');

          CREATE COLLATION public.custom_en_utf8 (provider = libc, locale = 'en_US.UTF-8');
          CREATE TABLE localized (id int PRIMARY KEY, label text COLLATE public.custom_en_utf8);
          CREATE INDEX localized_label_idx ON localized (label);
          INSERT INTO localized VALUES (1, 'one'), (2, 'two');
        SQL

        if [[ -f "${cfg.finalPackage}/lib/vchord.so" ]]; then
          psql -X -v ON_ERROR_STOP=1 -d immich <<'SQL'
            CREATE EXTENSION vector;
            CREATE EXTENSION vchord;
            CREATE TABLE embeddings (id int PRIMARY KEY, emb vector(4));
            CREATE INDEX embeddings_vchord_idx ON embeddings USING vchordrq (emb vector_l2_ops);
            INSERT INTO embeddings VALUES (1, '[1,2,3,4]'), (2, '[4,3,2,1]');
        SQL
        fi

        get_relfilenode() {
          psql -X -At -v ON_ERROR_STOP=1 -d immich -c "SELECT relfilenode FROM pg_class WHERE relname = '$1';"
        }

        # 1. Clean state: script must be a no-op (index relfilenodes unchanged).
        node_before="$(get_relfilenode items_name_idx)"
        ${lib.getExe refreshScript}
        node_after="$(get_relfilenode items_name_idx)"
        [[ "$node_before" == "$node_after" ]]

        # 2. Simulate glibc bump across template1, postgres, and immich.
        psql -X -v ON_ERROR_STOP=1 -d postgres -c "
          UPDATE pg_database SET datcollversion = '2.00' WHERE datname IN ('template1', 'postgres', 'immich');
        "
        ${lib.getExe refreshScript}

        node_reindexed="$(get_relfilenode items_name_idx)"
        [[ "$node_reindexed" != "$node_before" ]]

        for db in template1 postgres immich; do
          recorded="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT datcollversion FROM pg_database WHERE datname = '$db';")"
          [[ "$recorded" == "$actual_ver" ]]
        done

        # Verify connecting to immich no longer emits a collation mismatch warning.
        warn_output="$(psql -X -d immich -c "SELECT 1;" 2>&1 >/dev/null)"
        [[ "$warn_output" != *"collation version mismatch"* ]]

        # 3. Simulate used pg_collation mismatch AND unused pg_collation mismatch.
        #    Only the used collation should trigger reindex + refresh; unused collation must be ignored.
        psql -X -v ON_ERROR_STOP=1 -d immich <<'SQL'
          CREATE COLLATION public.unused_en_utf8 (provider = libc, locale = 'en_US.UTF-8');
          UPDATE pg_collation SET collversion = '0.0' WHERE collname IN ('custom_en_utf8', 'unused_en_utf8');
        SQL
        loc_node_before="$(get_relfilenode localized_label_idx)"
        ${lib.getExe refreshScript}
        loc_node_after="$(get_relfilenode localized_label_idx)"
        [[ "$loc_node_after" != "$loc_node_before" ]]

        used_ver="$(psql -X -At -v ON_ERROR_STOP=1 -d immich -c "SELECT collversion FROM pg_collation WHERE collname = 'custom_en_utf8';")"
        unused_ver="$(psql -X -At -v ON_ERROR_STOP=1 -d immich -c "SELECT collversion FROM pg_collation WHERE collname = 'unused_en_utf8';")"
        [[ "$used_ver" == "$actual_ver" ]]
        [[ "$unused_ver" == "0.0" ]]

        # Re-running with only the unused collation mismatched must be a no-op.
        loc_node_noop="$(get_relfilenode localized_label_idx)"
        ${lib.getExe refreshScript}
        [[ "$(get_relfilenode localized_label_idx)" == "$loc_node_noop" ]]

        # 4. Fail-safe test: when REINDEX fails (lock timeout), script exits non-zero and does NOT refresh datcollversion.
        psql -X -v ON_ERROR_STOP=1 -d postgres -c "UPDATE pg_database SET datcollversion = '2.00' WHERE datname = 'immich';"
        psql -X -v ON_ERROR_STOP=1 -d immich -c "BEGIN; LOCK TABLE items IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(10);" >/dev/null 2>&1 &
        locker_pid=$!

        # Wait until the lock is actually acquired.
        for _ in $(seq 1 50); do
          locked="$(psql -X -At -v ON_ERROR_STOP=1 -d immich -c "SELECT count(*) FROM pg_locks WHERE relation = 'items'::regclass AND mode = 'AccessExclusiveLock' AND granted;")"
          [[ "$locked" -ge 1 ]] && break
          sleep 0.1
        done

        if LOCK_TIMEOUT=1s ${lib.getExe refreshScript}; then
          echo "Expected refreshScript to fail on lock timeout" >&2
          kill "$locker_pid" 2>/dev/null || true
          exit 1
        fi
        kill "$locker_pid" 2>/dev/null || true
        wait "$locker_pid" 2>/dev/null || true

        still_old="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT datcollversion FROM pg_database WHERE datname = 'immich';")"
        [[ "$still_old" == "2.00" ]]

        # 5. Standby mode skips cleanly without modifying mismatched metadata.
        touch "$pgdata/standby.signal"
        ${lib.getExe refreshScript}
        still_old_standby="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT datcollversion FROM pg_database WHERE datname = 'immich';")"
        [[ "$still_old_standby" == "2.00" ]]
        rm -f "$pgdata/standby.signal"

        # Final recovery run succeeds once lock and standby.signal are gone.
        ${lib.getExe refreshScript}
        final_ver="$(psql -X -At -v ON_ERROR_STOP=1 -d postgres -c "SELECT datcollversion FROM pg_database WHERE datname = 'immich';")"
        [[ "$final_ver" == "$actual_ver" ]]

        touch $out
      '';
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

    system.checks = lib.optional (
      pkgs.stdenv.hostPlatform == pkgs.stdenv.buildPlatform
    ) testPostgresqlCollationRefresh;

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
        PGDATA = cfg.dataDir;
        PGPORT = toString cfg.settings.port;
        LOCK_TIMEOUT = collationCfg.lockTimeout;
      };

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.superUser;
        Group = cfg.superUser;
        TimeoutStartSec = collationCfg.timeoutStartSec;
        ExecStart = lib.getExe refreshScript;
      };
    };
  };
}
