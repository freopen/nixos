{ config, ... }:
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
    "bytes_sent"
    "request_time"
    "upstream_response_time"
    "ssl_protocol"
    "ssl_cipher"
  ];
  jsonFields = builtins.concatStringsSep "," (map (field: ''"${field}":"''$${field}"'') logFields);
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
          histogram_buckets = [
            0.005
            0.01
            0.025
            0.05
            0.1
            0.25
            0.5
            1
            2.5
            5
            10
          ];
        }
      ];
    };
  };

  services.monitoring.metrics = {
    nginx = config.services.prometheus.exporters.nginx.port;
    nginxlog = config.services.prometheus.exporters.nginxlog.port;
  };
}
