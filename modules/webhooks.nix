{
  config,
  lib,
  ...
}:
let
  cfg = config.services.webhooks;
  webhookHost = "hooks.freopen.org";
  certificateDirectory = config.security.acme.certs.${webhookHost}.directory;
  hookMap = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      tag: proxyPass: "${builtins.toJSON tag} ${builtins.toJSON proxyPass};"
    ) cfg.hooks
  );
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
    local.pythonApps.mail-to-webhook = {
      src = ./mail_to_webhook.py;
      pythonPackages = ps: [
        ps.httpx
        ps.pydantic
      ];
      settings = {
        host = webhookHost;
        connect_host = "::1";
        port = 443;
        timeout = 30.0;
      };
      integrationTest = {
        name = "test-mail-to-webhook";
        testFile = ./test_mail_to_webhook.py;
        env = pkg: { MAIL_TO_WEBHOOK_BIN = lib.getExe pkg; };
      };
    };
    age.secrets.webhooks = {
      file = ../secrets/webhooks.age;
      owner = "nginx";
      group = "nginx";
    };

    networking.firewall.allowedTCPPorts = [ 25 ];
    networking.allocatedPorts.opensmtpd = 25;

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

    services.nginx.virtualHosts.${webhookHost} = {
      forceSSL = true;
      enableACME = true;
      locations."/".return = "404";
      locations."/h/" = {
        proxyPass = "$webhook_proxy_pass";
        extraConfig = ''
          include ${config.age.secrets.webhooks.path};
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

        pki ${webhookHost} cert "/run/credentials/opensmtpd.service/cert.pem"
        pki ${webhookHost} key "/run/credentials/opensmtpd.service/key.pem"

        listen on 0.0.0.0 tls pki ${webhookHost} hostname ${webhookHost}
        listen on :: tls pki ${webhookHost} hostname ${webhookHost}

        table webhook-recipients { "@${webhookHost}" = "webhooks" }

        action "webhook" mda "${config.local.pythonApps.mail-to-webhook.exe}" \
          user webhooks virtual <webhook-recipients>
        match from any for domain ${webhookHost} action "webhook"
      '';
    };

    security.acme.certs.${webhookHost}.postRun = ''
      systemctl restart opensmtpd.service
    '';
    systemd.services.opensmtpd = {
      after = [ "acme-${webhookHost}.service" ];
      requires = [ "acme-${webhookHost}.service" ];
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
