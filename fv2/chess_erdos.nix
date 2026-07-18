{ chess_erdos, const, ... }:
{
  imports = [
    chess_erdos.nixosModules.default
  ];
  services.chess_erdos = {
    enable = true;
  };
  environment.persistence."/nix/persist".directories = [
    {
      directory = "/var/lib/chess_erdos";
      user = "chess_erdos";
      group = "chess_erdos";
      mode = "0750";
    }
  ];
  services.grafana-alloy-freopen.metrics.chess_erdos = const.ports.chess_erdos_metrics;
  services.nginx.virtualHosts."freopen.org" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString const.ports.chess_erdos}/";
    };
    extraConfig = ''
      ssl_client_certificate ${../common/cloudflare_auth_origin_pull.pem};
      ssl_verify_client on;
    '';
  };
}
