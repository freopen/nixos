{
  config,
  pkgs,
  ...
}:
let
  port = 2368;
in
{
  services.rootlessContainers.ghost = {
    image = "index.docker.io/ghost:6-alpine";
    volumes = [
      "/var/lib/ghost/content:/var/lib/ghost/content"
    ];
    environment = {
      url = "https://ayrlin.freopen.org";
      database__client = "sqlite3";
      database__connection__filename = "/var/lib/ghost/content/data/ghost.db";
      database__connection__useNullAsDefault = "true";
      database__connection__debug = "false";
      security__staffDeviceVerification = "false";
    };
    ports = [ "127.0.0.1:${toString port}:2368" ];
  };

  services.nginx.virtualHosts."ayrlin.freopen.org" = {
    forceSSL = true;
    enableACME = true;
    locations."/".proxyPass = "http://127.0.0.1:${toString port}/";
  };

  age.secrets.ghost-backup.file = ../secrets/ghost_backup.age;
  services.restic.backups.ghost = {
    environmentFile = config.age.secrets.ghost-backup.path;
    paths = [ "/var/lib/ghost/content" ];
    backupPrepareCommand = ''
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/ghost/content/data/ghost.db ".backup /var/lib/ghost/content/data/ghost.db.bak"
    '';
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 2"
      "--keep-monthly 1"
      "--keep-yearly 1"
    ];
    user = "ghost";
  };
}
