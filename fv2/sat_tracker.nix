{
  config,
  const,
  ...
}:
{
  age.secrets.sat-tracker-config = {
    file = ../secrets/sat_tracker.age;
    owner = "sat-tracker";
    group = "sat-tracker";
    mode = "0400";
  };

  users.groups.sat-tracker = { };
  users.users.sat-tracker = {
    isSystemUser = true;
    createHome = true;
    home = "/var/lib/sat-tracker";
    autoSubUidGidRange = true;
    group = "sat-tracker";
    linger = true;
  };

  environment.persistence."/nix/persist".directories = [
    {
      directory = "/var/lib/sat-tracker";
      user = "sat-tracker";
      group = "sat-tracker";
      mode = "0750";
    }
  ];

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      autoPrune.enable = true;
    };
    oci-containers = {
      backend = "podman";
      containers.sat-tracker = {
        image = "ghcr.io/freopen/sat-tracker:latest";
        pull = "newer";
        podman.user = "sat-tracker";
        entrypoint = "/app/sat-tracker";
        workdir = "/var/lib/sat-tracker";
        volumes = [
          "/var/lib/sat-tracker:/var/lib/sat-tracker"
          "${config.age.secrets.sat-tracker-config.path}:/var/lib/sat-tracker/config.yaml:ro"
        ];
        extraOptions = [
          "--userns=keep-id:uid=65532,gid=65532"
        ];
        ports = [
          "127.0.0.1:${toString const.ports.sat_tracker}:8080"
        ];
      };
    };
  };

  systemd.services.podman-sat-tracker = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    restartTriggers = [ config.age.secrets.sat-tracker-config.file ];
    unitConfig = {
      StartLimitBurst = 3;
      StartLimitIntervalSec = 60 * 60;
    };
    serviceConfig.RestartSec = 10;
  };

  services.webhooks.hooks.sat-tracker = "http://127.0.0.1:${toString const.ports.sat_tracker}/mail";
  services.webhooks.hooks.sat-tracker-tg = "http://127.0.0.1:${toString const.ports.sat_tracker}/tg";
}
