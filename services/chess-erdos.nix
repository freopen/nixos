{ chess_erdos, ... }:
let
  port = 3001;
  metricsPort = 4001;
in
{
  imports = [
    chess_erdos.nixosModules.default
  ];

  services.chess_erdos.enable = true;
  networking.allocatedPorts = {
    chess-erdos = port;
    chess-erdos-metrics = metricsPort;
  };

  # chess-erdos builds with __noChroot = true (network access during cargo/pnpm build)
  # and uses fenix from nix-community.
  nix.settings = {
    sandbox = "relaxed";
    substituters = [ "https://nix-community.cachix.org" ];
    trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  environment.persistence."/nix/persist".directories = [
    {
      directory = "/var/lib/chess_erdos";
      user = "chess_erdos";
      group = "chess_erdos";
      mode = "0750";
    }
  ];

  services.monitoring.metrics.chess_erdos = metricsPort;

  services.nginx.virtualHosts."freopen.org" = {
    forceSSL = true;
    enableACME = true;
    locations."/".proxyPass = "http://127.0.0.1:${toString port}/";
    extraConfig = ''
      ssl_client_certificate ${./cloudflare_auth_origin_pull.pem};
      ssl_verify_client on;
    '';
  };
}
