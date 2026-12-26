{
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

  services.backup = {
    paths = [ "/var/lib/ghost/content" ];
    exclude = [
      "/var/lib/ghost/content/data/ghost.db"
      "/var/lib/ghost/content/data/ghost.db-shm"
      "/var/lib/ghost/content/data/ghost.db-wal"
    ];
    prepare.ghost = {
      user = "ghost";
      script = ''
        tmp="/var/lib/ghost/content/data/ghost.db.bak.tmp"
        rm -f "$tmp"
        ${pkgs.sqlite}/bin/sqlite3 /var/lib/ghost/content/data/ghost.db ".backup $tmp"
        mv -f "$tmp" /var/lib/ghost/content/data/ghost.db.bak
      '';
    };
  };
}
