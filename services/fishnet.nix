{
  config,
  lib,
  pkgs,
  ...
}:
let
  dataDir = "/var/lib/fishnet";
in
{
  assertions = [
    {
      assertion = config.users.users.fishnet.home == dataDir;
      message = "fishnet home must point to persisted ${dataDir} so .fishnet-stats is preserved.";
    }
  ];

  age.secrets.fishnet.file = ../secrets/fishnet.age;

  users.groups.fishnet = { };
  users.users.fishnet = {
    isSystemUser = true;
    home = dataDir;
    group = "fishnet";
  };

  environment.persistence."/nix/persist".directories = [
    {
      directory = dataDir;
      user = "fishnet";
      group = "fishnet";
      mode = "0750";
    }
  ];

  services.backup.paths = [ "${dataDir}/.fishnet-stats" ];

  systemd.services.fishnet = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "fishnet";
      Group = "fishnet";
      LoadCredential = "key:${config.age.secrets.fishnet.path}";
      ExecStart = "${lib.getExe pkgs.fishnet} --no-conf --key-file %d/key --cores all run";
      WorkingDirectory = dataDir;
      StateDirectory = "fishnet";
      StateDirectoryMode = "0750";
      Restart = "always";
      KillMode = "mixed";
      CPUSchedulingPolicy = "idle";
      IOSchedulingClass = "idle";
      Nice = 19; # Mark process as nice for monitoring
      PrivateTmp = true;
    };
  };
}
