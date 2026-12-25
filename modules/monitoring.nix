{
  config,
  lib,
  ...
}:
let
  cfg = config.services.monitoring;
  quote = builtins.toJSON;
  sanitizeLabel = lib.replaceStrings [ "-" "." "/" ":" ] [ "_" "_" "_" "_" ];

  nonBindFileSystems = lib.attrNames (
    lib.filterAttrs (_: fs: !(builtins.elem "bind" (fs.options or [ ]))) config.fileSystems
  );
  allMountpoints = lib.unique (nonBindFileSystems ++ cfg.mountpoints);
  mountpointsRegex = "^(" + lib.concatMapStringsSep "|" lib.escapeRegex allMountpoints + ")$";

  renderPortScrape =
    name: port:
    let
      id = sanitizeLabel name;
      keepRegex = cfg.metricKeepRegex.${name} or null;
      extraRelabel = cfg.metricRelabelConfig.${name} or "";
      hasRelabel = keepRegex != null || extraRelabel != "";
      forwardTarget =
        if hasRelabel then
          "prometheus.relabel.${id}.receiver"
        else
          "prometheus.remote_write.grafana.receiver";
    in
    ''
      prometheus.scrape ${quote id} {
        targets = [
          {
            "__address__" = ${quote "127.0.0.1:${toString port}"},
            "instance" = ${quote config.networking.hostName},
          },
        ]
        job_name = ${quote name}
        forward_to = [${forwardTarget}]
      }
    ''
    + lib.optionalString hasRelabel ''
      prometheus.relabel ${quote id} {
        forward_to = [prometheus.remote_write.grafana.receiver]
      ${
        lib.optionalString (keepRegex != null) ''
          rule {
            source_labels = ["__name__"]
            regex = ${quote keepRegex}
            action = "keep"
          }
        ''
      }${extraRelabel}}
    '';

  baseConfig = ''
    local.file "grafana_key" {
      filename = "/run/credentials/alloy.service/grafana_key"
      is_secret = true
    }

    // Logs: journald -> relabel_rules -> Grafana Loki
    loki.write "grafana" {
      endpoint {
        url = "https://logs-prod-eu-west-0.grafana.net/loki/api/v1/push"

        basic_auth {
          username = "336555"
          password = local.file.grafana_key.content
        }
      }
    }

    loki.relabel "journald" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label = "unit"
      }

      rule {
        source_labels = ["unit", "__journal_syslog_identifier"]
        regex = ";(.+)"
        target_label = "unit"
      }

      rule {
        source_labels = ["unit"]
        target_label = "service_name"
      }

      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label = "level"
      }

      rule {
        source_labels = ["__journal__hostname"]
        target_label = "host"
      }
    }

    loki.source.journal "journald" {
      relabel_rules = loki.relabel.journald.rules
      forward_to = [loki.write.grafana.receiver]
      format_as_json = false
    }

    // Traces: OTLP receiver -> batch -> Grafana Tempo (app traces only; Alloy self-tracing disabled)
    otelcol.auth.basic "grafana" {
      username = "333068"
      password = local.file.grafana_key.content
    }

    otelcol.exporter.otlp "default" {
      client {
        endpoint = "tempo-eu-west-0.grafana.net:443"
        auth = otelcol.auth.basic.grafana.handler
      }
    }

    otelcol.processor.batch "default" {
      output {
        traces = [otelcol.exporter.otlp.default.input]
      }
    }

    otelcol.receiver.otlp "default" {
      grpc {
        endpoint = "127.0.0.1:4317"
      }

      output {
        traces = [otelcol.processor.batch.default.input]
      }
    }

    // Metrics destination: Grafana Cloud Prometheus
    prometheus.remote_write "grafana" {
      external_labels = {
        "host" = ${quote config.networking.hostName},
      }

      endpoint {
        url = "https://prometheus-prod-01-eu-west-0.grafana.net/api/prom/push"

        basic_auth {
          username = "675169"
          password = local.file.grafana_key.content
        }
      }
    }

    // Host and systemd metrics (trimmed for Grafana Cloud free-tier series budget)
    prometheus.exporter.unix "default" {
      include_exporter_metrics = false
      enable_collectors = ["systemd"]
      disable_collectors = [
        "arp",
        "bcache",
        "bonding",
        "btrfs",
        "cooling",
        "dmi",
        "edac",
        "fibrechannel",
        "hwmon",
        "infiniband",
        "ipvs",
        "mdadm",
        "nfs",
        "nfsd",
        "nvme",
        "powersupplyclass",
        "rapl",
        "schedstat",
        "selinux",
        "softnet",
        "tapestats",
        "thermal_zone",
        "zfs",
      ]

      systemd {
        unit_include = ".+\\.(service|timer|mount)"
      }
    }

    prometheus.relabel "unix" {
      forward_to = [prometheus.remote_write.grafana.receiver]

      // Keep only declared non-bind filesystems and opted-in mountpoints (drop bind-mount duplicates).
      rule {
        source_labels = ["mountpoint"]
        regex = ${quote mountpointsRegex}
        target_label = "__tmp_keep_mount"
        replacement = "1"
      }

      rule {
        source_labels = ["__name__", "__tmp_keep_mount"]
        regex = "node_filesystem_.+;"
        action = "drop"
      }

      rule {
        regex = "__tmp_keep_mount"
        action = "labeldrop"
      }

      rule {
        source_labels = ["__name__", "state"]
        regex = "node_systemd_unit_state;(activating|deactivating)"
        action = "drop"
      }
    }

    prometheus.scrape "unix" {
      targets = prometheus.exporter.unix.default.targets
      forward_to = [prometheus.relabel.unix.receiver]
    }

    // Alloy self-health metrics (trimmed from ~1,166 series down to ~25 core pipeline metrics)
    prometheus.exporter.self "default" {}

    prometheus.relabel "alloy" {
      forward_to = [prometheus.remote_write.grafana.receiver]

      rule {
        source_labels = ["__name__"]
        regex = "up|alloy_build_info|alloy_component_controller_running_components|prometheus_remote_storage_(samples_total|samples_failed_total|samples_dropped_total|samples_pending|highest_timestamp_in_seconds|queue_highest_sent_timestamp_seconds)|loki_write_(sent_entries_total|sent_bytes_total|dropped_entries_total|dropped_bytes_total)|otelcol_exporter_(sent_spans_total|send_failed_spans_total)|process_(resident_memory_bytes|cpu_seconds_total|open_fds|start_time_seconds)"
        action = "keep"
      }
    }

    prometheus.scrape "alloy" {
      targets = prometheus.exporter.self.default.targets
      forward_to = [prometheus.relabel.alloy.receiver]
    }
  '';

  metricsConfig = lib.concatMapStrings (name: renderPortScrape name cfg.metrics.${name}) (
    lib.attrNames cfg.metrics
  );
in
{
  options.services.monitoring = {
    enable = lib.mkEnableOption "Grafana Cloud monitoring via Alloy";
    metrics = lib.mkOption {
      type = lib.types.attrsOf lib.types.port;
      default = { };
      description = "Map of Prometheus job names to local loopback ports scraped by Alloy.";
    };
    metricKeepRegex = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Optional per-job RE2 regex of metric __name__ values to keep via prometheus.relabel.";
    };
    metricRelabelConfig = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      description = "Optional per-job raw Alloy rule blocks appended to prometheus.relabel.";
    };
    mountpoints = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional filesystem mountpoints (beyond non-bind config.fileSystems) to keep in node_filesystem_* metrics.";
    };
  };

  config = lib.mkIf cfg.enable {
    networking.allocatedPorts = {
      alloy-otlp-grpc = 4317;
      cadvisor = config.services.cadvisor.port;
    };
    age.secrets.grafana.file = ../secrets/grafana.age;

    services.alloy.enable = true;

    systemd.services.alloy.serviceConfig.LoadCredential = [
      "grafana_key:${config.age.secrets.grafana.path}"
    ];

    # Enable cgroup v2 disk I/O accounting for per-unit metrics.
    systemd.settings.Manager.DefaultIOAccounting = true;

    services.cadvisor = {
      enable = true;
      listenAddress = "127.0.0.1";
      extraOptions = [
        "-docker_only=true"
        "-raw_cgroup_prefix_whitelist=/system.slice/,/user.slice/"
        "-disable_root_cgroup_stats=true"
        "-store_container_labels=false"
        "-enable_metrics=cpu,memory,diskIO,oom_event,process"
        "-housekeeping_interval=30s"
        "-global_housekeeping_interval=1m"
        "-max_housekeeping_interval=1m"
        "-event_storage_event_limit=default=0"
        "-event_storage_age_limit=default=0"
      ];
    };

    services.monitoring = {
      metrics.cadvisor = config.services.cadvisor.port;
      metricKeepRegex.cadvisor = "up|container_(cpu_usage_seconds_total|memory_working_set_bytes|memory_rss|memory_swap|blkio_device_usage_total|oom_events_total|file_descriptors|processes)";
      metricRelabelConfig.cadvisor = ''
        // Keep only systemd services (including nested sub-slices like system-immich.slice) and top-level user slices.
        rule {
          source_labels = ["__name__", "id"]
          regex = "up;.*|container_.+;/system\\.slice/(.+/)?[^/]+\\.service|container_.+;/user\\.slice/user-[0-9]+\\.slice"
          action = "keep"
        }

        rule {
          source_labels = ["id"]
          regex = "^/(?:system|user)\\.slice/(?:.+/)?([^/]+)$"
          target_label = "unit"
          replacement = "$1"
        }

        rule {
          source_labels = ["__name__", "operation"]
          regex = "container_blkio_device_usage_total;(Async|Sync|Total)"
          action = "drop"
        }

        rule {
          regex = "id|name|image|major|minor"
          action = "labeldrop"
        }
      '';
    };

    environment.etc."alloy/base.alloy".text = baseConfig;
    environment.etc."alloy/metrics.alloy" = lib.mkIf (cfg.metrics != { }) {
      text = metricsConfig;
    };
  };
}
