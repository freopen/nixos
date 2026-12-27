{
  config,
  lib,
  ...
}:
let
  logFields = [
    "remote_addr"
    "http_x_forwarded_for"
    "http_cf_ipcountry"
    "request_method"
    "host"
    "request_uri"
    "server_protocol"
    "status"
    "request_length"
    "http_referer"
    "http_user_agent"
    "body_bytes_sent"
    "bytes_sent"
    "request_time"
    "upstream_response_time"
    "ssl_protocol"
    "ssl_cipher"
  ];
  jsonFields = builtins.concatStringsSep "," (map (field: ''"${field}":"''$${field}"'') logFields);
  publicVhosts = lib.attrNames (
    lib.filterAttrs (h: v: h != "localhost" && !v.default) config.services.nginx.virtualHosts
  );
in
{
  networking.firewall.allowedTCPPorts = [
    80
    443
  ];
  networking.allocatedPorts = {
    nginx-http = 80;
    nginx-https = 443;
    prometheus-nginx = config.services.prometheus.exporters.nginx.port;
    prometheus-nginxlog = config.services.prometheus.exporters.nginxlog.port;
    prometheus-node-cert = config.services.prometheus.exporters.node-cert.port;
  };

  services.nginx = {
    enable = true;
    enableReload = true;
    statusPage = true;
    recommendedTlsSettings = true;
    recommendedOptimisation = true;
    recommendedProxySettings = true;
    recommendedGzipSettings = true;
    recommendedBrotliSettings = true;
    commonHttpConfig = ''
      log_format json_combined escape=json '{${jsonFields}}';
      access_log /var/log/nginx/access.log json_combined;
    '';
    virtualHosts."_" = {
      default = true;
      rejectSSL = true;
      locations."/".return = "444";
    };
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = "freopen@freopen.org";
  };
  environment.persistence."/nix/persist".directories = [ "/var/lib/acme" ];

  services.prometheus.exporters = {
    nginx = {
      enable = true;
      listenAddress = "127.0.0.1";
    };
    nginxlog = {
      enable = true;
      listenAddress = "127.0.0.1";
      group = "nginx";
      settings.namespaces = [
        {
          name = "nginx";
          source.files = [ "/var/log/nginx/access.log" ];
          format = "{${jsonFields}}";
          labels.app = "nginx";
          relabel_configs = [
            {
              target_label = "vhost";
              from = "host";
              whitelist = publicVhosts;
            }
          ];
          histogram_buckets = [
            0.01
            0.05
            0.1
            0.25
            0.5
            1
            5
          ];
        }
      ];
    };
    node-cert = {
      enable = true;
      listenAddress = "127.0.0.1";
      paths = map (d: "/var/lib/acme/${d}") (builtins.attrNames config.security.acme.certs);
      includeGlobs = [ "cert.pem" ];
    };
  };

  services.monitoring = {
    metrics = {
      nginx = config.services.prometheus.exporters.nginx.port;
      nginxlog = config.services.prometheus.exporters.nginxlog.port;
      node_cert = config.services.prometheus.exporters.node-cert.port;
    };
    metricKeepRegex = {
      nginx = "up|nginx_.*";
      nginxlog = "up|nginx_http_(response_count_total|request_size_bytes|response_size_bytes|response_time_seconds_hist_(bucket|count|sum))|nginx_parse_errors_total";
      node_cert = "up|ssl_certificate_expiry_(seconds|failed)";
    };
    metricRelabelConfig.node_cert = ''
      rule {
        source_labels = ["__name__", "path"]
        regex = "up;.*|ssl_certificate_expiry_.+;/var/lib/acme/[^/]+/cert\\.pem"
        action = "keep"
      }

      rule {
        source_labels = ["path"]
        regex = "^/var/lib/acme/([^/]+)/cert\\.pem$"
        target_label = "domain"
        replacement = "$1"
      }
    '';
  };
}
