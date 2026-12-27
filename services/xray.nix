{ config, ... }:
let
  nginxProxyPort = 8443; # Must match fallback dest in encrypted secrets/xray.age
in
{
  age.secrets.xray.file = ../secrets/xray.age;
  networking.firewall.allowedTCPPorts = [ 443 ];
  networking.allocatedPorts.nginx-proxy = nginxProxyPort;

  services.xray = {
    enable = true;
    settingsFile = config.age.secrets.xray.path;
  };
  systemd.services.xray.restartTriggers = [ config.age.secrets.xray.file ];

  # Xray owns IPv4 :443 and forwards non-Xray HTTPS traffic to Nginx via PROXY protocol.
  services.nginx = {
    defaultListen = [
      {
        addr = "*";
        port = 80;
        ssl = false;
      }
      {
        addr = "[::]";
        port = 443;
        ssl = true;
      }
      {
        addr = "127.0.0.1";
        port = nginxProxyPort;
        proxyProtocol = true;
        ssl = true;
      }
    ];
    commonHttpConfig = ''
      set_real_ip_from 127.0.0.1;
      real_ip_header proxy_protocol;
    '';
  };
}
