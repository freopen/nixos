{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.webhooks;
  certificateDirectory = config.security.acme.certs."hooks.freopen.org".directory;
  hookMap = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      tag: proxyPass: "${builtins.toJSON tag} ${builtins.toJSON proxyPass};"
    ) cfg.hooks
  );
  mailToWebhook = pkgs.writeShellApplication {
    name = "mail-to-webhook";
    runtimeInputs = [
      pkgs.curl
      pkgs.gnused
    ];
    text = ''
      localPart="''${ORIGINAL_RECIPIENT%@*}"
      hash="''${localPart%%_*}"
      tag="''${localPart#*_}"

      if [[ ! "$hash" =~ ^[0-9a-fA-F]{32}$ || ! "$tag" =~ ^[a-zA-Z0-9.-]+$ ]]; then
        echo "invalid webhook recipient" >&2
        exit 0
      fi

      if ! status=$(
        sed '1,/^\r\{0,1\}$/d' |
          curl \
            --silent \
            --show-error \
            --output /dev/null \
            --write-out '%{http_code}' \
            --resolve 'hooks.freopen.org:443:[::1]' \
            --data-urlencode 'message@-' \
            "https://hooks.freopen.org/h/$hash/$tag"
      ); then
        exit 75
      fi

      case "$status" in
        2??) exit 0 ;;
        429) exit 75 ;;
        4??) exit 0 ;;
        5??) exit 75 ;;
        *) exit 65 ;;
      esac
    '';
  };
in
{
  options.services.webhooks = {
    hooks = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        deploy = "http://127.0.0.1:9000/";
      };
      description = "Map of webhook tags to nginx proxy_pass targets.";
    };
  };

  config = lib.mkIf (cfg.hooks != { }) {
    age.secrets.webhooks = {
      file = ../secrets/webhooks.age;
      owner = "nginx";
      group = "nginx";
    };

    networking.firewall.allowedTCPPorts = [ 25 ];

    users.groups.webhooks = { };
    users.users.webhooks = {
      isSystemUser = true;
      group = "webhooks";
    };

    services.nginx.commonHttpConfig = ''
      map $secure_link $webhook_proxy_pass {
        default "";
        ${hookMap}
      }

      limit_req_zone $binary_remote_addr zone=webhooks:10m rate=1r/s;
    '';

    services.nginx.virtualHosts."hooks.freopen.org" = {
      forceSSL = true;
      enableACME = true;
      locations."/h/" = {
        proxyPass = "$webhook_proxy_pass";
        extraConfig = ''
          include ${config.age.secrets.webhooks.path};
          access_log off;
          limit_req zone=webhooks burst=10 nodelay;
          limit_req_status 429;
          if ($secure_link = "") {
            return 403;
          }
          if ($webhook_proxy_pass = "") {
            return 404;
          }
        '';
      };
    };

    services.opensmtpd = {
      enable = true;
      setSendmail = false;
      serverConfiguration = ''
        smtp max-message-size 1M
        smtp limit max-rcpt 1
        smtp limit max-mails 10

        pki hooks.freopen.org cert "/run/credentials/opensmtpd.service/cert.pem"
        pki hooks.freopen.org key "/run/credentials/opensmtpd.service/key.pem"

        listen on 0.0.0.0 tls pki hooks.freopen.org hostname hooks.freopen.org
        listen on :: tls pki hooks.freopen.org hostname hooks.freopen.org

        table webhook-recipients { "@hooks.freopen.org" = "webhooks" }

        action "webhook" mda "${mailToWebhook}/bin/mail-to-webhook" \
          user webhooks virtual <webhook-recipients>
        match from any for domain hooks.freopen.org action "webhook"
      '';
    };

    security.acme.certs."hooks.freopen.org".postRun = ''
      systemctl restart opensmtpd.service
    '';
    systemd.services.opensmtpd = {
      after = [ "acme-hooks.freopen.org.service" ];
      requires = [ "acme-hooks.freopen.org.service" ];
      serviceConfig.LoadCredential = [
        "cert.pem:${certificateDirectory}/fullchain.pem"
        "key.pem:${certificateDirectory}/key.pem"
      ];
    };

    environment.persistence."/nix/persist".directories = [
      {
        directory = "/var/spool/smtpd";
        user = "root";
        group = "root";
        mode = "0711";
      }
    ];
  };
}
