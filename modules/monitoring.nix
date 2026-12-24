{
  config,
  lib,
  ...
}:
let
  cfg = config.services.monitoring;
  quote = builtins.toJSON;
  sanitizeLabel = lib.replaceStrings [ "-" "." "/" ":" ] [ "_" "_" "_" "_" ];

  renderPortScrape = name: port: ''
    prometheus.scrape ${quote (sanitizeLabel name)} {
      targets = [
        {
          "__address__" = ${quote "127.0.0.1:${toString port}"},
          "instance" = ${quote config.networking.hostName},
        },
      ]
      job_name = ${quote name}
      forward_to = [prometheus.remote_write.grafana.receiver]
    }
  '';

  baseConfig = ''
    local.file "grafana_key" {
      filename = "/run/credentials/alloy.service/grafana_key"
      is_secret = true
    }

    // Logs: journald -> relabel -> Grafana Loki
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
      forward_to = [loki.write.grafana.receiver]

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label = "unit"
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
      forward_to = [loki.relabel.journald.receiver]
      format_as_json = true
    }

    // Traces: OTLP receiver -> batch -> Grafana Tempo
    tracing {
      write_to = [otelcol.processor.batch.default.input]
    }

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

    // Host, systemd, and Alloy self metrics
    prometheus.exporter.unix "default" {
      include_exporter_metrics = true
      enable_collectors = [ "systemd" ]

      systemd {
        unit_include = ".+"
      }
    }

    prometheus.scrape "unix" {
      targets = prometheus.exporter.unix.default.targets
      forward_to = [prometheus.remote_write.grafana.receiver]
    }

    prometheus.exporter.self "default" {}

    prometheus.scrape "alloy" {
      targets = prometheus.exporter.self.default.targets
      forward_to = [prometheus.remote_write.grafana.receiver]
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
  };

  config = lib.mkIf cfg.enable {
    networking.allocatedPorts.alloy-otlp-grpc = 4317;
    age.secrets.grafana.file = ../secrets/grafana.age;

    services.alloy.enable = true;

    systemd.services.alloy.serviceConfig.LoadCredential = [
      "grafana_key:${config.age.secrets.grafana.path}"
    ];

    environment.etc."alloy/base.alloy".text = baseConfig;
    environment.etc."alloy/metrics.alloy" = lib.mkIf (cfg.metrics != { }) {
      text = metricsConfig;
    };
  };
}
