{ config, ... }:
let
  port = 8081;
in
{
  age.secrets.sat-tracker-config = {
    file = ../secrets/sat_tracker.age;
    owner = "sat-tracker";
    group = "sat-tracker";
    mode = "0400";
  };

  services.rootlessContainers.sat-tracker = {
    image = "ghcr.io/freopen/sat-tracker:latest";
    entrypoint = "/app/sat-tracker";
    workdir = "/var/lib/sat-tracker";
    containerUid = 65532; # Distroless nonroot image runs as 65532:65532
    volumes = [
      "/var/lib/sat-tracker:/var/lib/sat-tracker"
      "${config.age.secrets.sat-tracker-config.path}:/var/lib/sat-tracker/config.yaml:ro"
    ];
    ports = [ "127.0.0.1:${toString port}:8080" ];
    restartTriggers = [ config.age.secrets.sat-tracker-config.file ];
  };

  services.webhooks.hooks = {
    sat-tracker = "http://127.0.0.1:${toString port}/mail";
    sat-tracker-tg = "http://127.0.0.1:${toString port}/tg";
  };
}
