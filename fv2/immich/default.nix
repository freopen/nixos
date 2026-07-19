{ const, pkgs, ... }:
{
  imports = [ ./rclone.nix ];
  services = {
    immich = {
      enable = true;
      package = pkgs.unstable.immich;
      port = const.ports.immich;
      environment = {
        IMMICH_TELEMETRY_INCLUDE = "job,host,api";
        IMMICH_API_METRICS_PORT = toString const.ports.immich_server_metrics;
        IMMICH_MICROSERVICES_METRICS_PORT = toString const.ports.immich_microservices_metrics;
      };
      machine-learning.environment.IMMICH_PORT = toString const.ports.immich_machine_learning;
    };
    nginx.virtualHosts."photos.freopen.org" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        proxyPass = "http://localhost:${toString const.ports.immich}/";
        proxyWebsockets = true;
        extraConfig = ''
          client_max_body_size 50000M;
          proxy_read_timeout 600s;
          proxy_send_timeout 600s;
          send_timeout 600s;
        '';
      };
    };
  };
  environment.persistence."/nix/persist".directories = [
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
  systemd.mounts =
    builtins.map
      (dir: {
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
      })
      [
        "library"
        "thumbs"
      ];
  networking.nftables.preCheckRuleset = ''
    sed 's/skuid immich-rclone/skuid nobody/g' -i ruleset.conf
  '';
  networking.nftables.tables.ratelimit = {
    name = "ratelimit";
    family = "inet";
    content = ''
      limit lim_gcp {
        rate over 1000 kbytes/second burst 1024 mbytes
      }
      chain immich {
        type filter hook input priority filter; policy accept;
        meta skuid immich-rclone ct direction reply limit name "lim_gcp" log drop
      }
    '';
  };
  services.grafana-alloy-freopen.metrics = {
    immich_server = const.ports.immich_server_metrics;
    immich_microservices = const.ports.immich_microservices_metrics;
  };
}
