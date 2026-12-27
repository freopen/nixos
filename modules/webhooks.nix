{
  config,
  lib,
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

    services.nginx.virtualHosts."hooks.freopen.org" = {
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

        pki hooks.freopen.org cert "/run/credentials/opensmtpd.service/cert.pem"
        pki hooks.freopen.org key "/run/credentials/opensmtpd.service/key.pem"

        listen on 0.0.0.0 tls pki hooks.freopen.org hostname hooks.freopen.org
        listen on :: tls pki hooks.freopen.org hostname hooks.freopen.org

        table webhook-recipients { "@hooks.freopen.org" = "webhooks" }

        action "webhook" mda "${config.local.pythonApps.mail-to-webhook.exe}" \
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
