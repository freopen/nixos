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
    ];
    text = ''
      localPart="''${ORIGINAL_RECIPIENT%@*}"
      hash="''${localPart%%_*}"
      tag="''${localPart#*_}"

      if [[ ! "$hash" =~ ^[0-9a-fA-F]{32}$ || ! "$tag" =~ ^[a-zA-Z0-9.-]+$ ]]; then
        echo "invalid webhook recipient" >&2
        exit 0
      fi

      curl_bin="''${CURL_BIN:-curl}"
      if ! status=$(
        "$curl_bin" \
          --silent \
          --show-error \
          --output /dev/null \
          --write-out '%{http_code}' \
          --resolve 'hooks.freopen.org:443:[::1]' \
          --header 'Content-Type: message/rfc822' \
          --data-binary '@-' \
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

  mockCurl = pkgs.writeShellScript "mock-curl" ''
    set -euo pipefail
    body=$(cat)
    printf '%s|%s\n' "''${*: -1}" "$body" >> "$MOCK_LOG"
    if [[ "''${MOCK_FAIL:-0}" == "1" ]]; then
      exit 7
    fi
    printf '%s' "$MOCK_STATUS"
  '';

  testMailToWebhook = pkgs.runCommand "test-mail-to-webhook" { } ''
    set -euo pipefail
    tmp=$(mktemp -d)
    log="$tmp/curl.log"

    export CURL_BIN="${mockCurl}"
    export MOCK_LOG="$log"
    valid="0123456789abcdef0123456789ABCDEF_sat-tracker@hooks.freopen.org"

    # Valid recipient -> 200 exits 0 and posts to expected URL with body
    MOCK_STATUS=200 ORIGINAL_RECIPIENT="$valid" \
      ${lib.getExe mailToWebhook} <<< "Subject: Test"
    grep -Fx 'https://hooks.freopen.org/h/0123456789abcdef0123456789ABCDEF/sat-tracker|Subject: Test' "$log"

    # Malformed recipient -> drops silently (exit 0) without calling curl
    : > "$log"
    MOCK_STATUS=200 ORIGINAL_RECIPIENT="bad_recipient@hooks.freopen.org" \
      ${lib.getExe mailToWebhook} <<< "ignored" 2>/dev/null
    [[ ! -s "$log" ]]

    # HTTP status -> sysexits mapping
    expect_code() {
      local expected=$1 status=$2 fail=''${3:-0} rc=0
      MOCK_STATUS="$status" MOCK_FAIL="$fail" ORIGINAL_RECIPIENT="$valid" \
        ${lib.getExe mailToWebhook} <<< "body" || rc=$?
      if [[ "$rc" -ne "$expected" ]]; then
        echo "status=$status fail=$fail: expected rc=$expected, got rc=$rc" >&2
        exit 1
      fi
    }

    expect_code 0 204
    expect_code 75 429
    expect_code 0 404
    expect_code 75 503
    expect_code 75 000 1

    touch $out
  '';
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
    system.checks = [ testMailToWebhook ];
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
