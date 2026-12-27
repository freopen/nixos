# Out-of-band GCS bucket contract (`gcs:immich`, project `storage-420210`, `us-east1`):
# - Default class is Standard (Always Free eligible for bucket-level ListObjects/WriteObject
#   and unarchived objects) with Soft Delete + Object Versioning (noncurrent versions expire
#   after 1d, immediately for `/.immich.bin` which Immich rewrites on startup).
# - Lifecycle rules transition live objects to Archive for ultra-low cold storage (~$0.0012/GB-mo):
#   `library/` media after 7d (other `library/` after 60d), `*-preview.jpeg.bin` after 14d;
#   grid thumbnails, `encoded-video/`, and `profile/` stay in Standard.
# - Day-to-day reads are shielded by the generous persistent VFS cache (`720d`, 10G min free)
#   and the nftables download cap below.
# - Hazards on Archive objects (not covered by Always Free):
#   * Never run bulk-read jobs (Checksum Mismatch, Extract Metadata: All, Generate Thumbnails: All):
#     triggers Archive retrieval ($0.05/GB) + egress ($0.12/GB) + Archive Class B ops ($0.50/10k).
#   * Never run global Storage Template Migration: TZ/template drift renames archived objects via
#     RewriteObject + DeleteObject, triggering Archive retrieval, Class A ops ($0.50/10k), and
#     365-day early-deletion fees.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  metricsPort = 5572;
  rcloneConfig = builtins.toFile "rclone.conf" (
    lib.generators.toINI { } {
      gcs = {
        type = "gcs";
        service_account_file = config.age.secrets.google_cloud_storage.path;
        no_check_bucket = true;
        bucket_policy_only = true;
      };
      crypt = {
        type = "crypt";
        remote = "gcs:immich";
        filename_encryption = "off";
      };
    }
  );
in
{
  age.secrets.rclone = {
    file = ../../secrets/rclone.age;
    owner = "immich-rclone";
    group = "immich-rclone";
  };
  age.secrets.google_cloud_storage = {
    file = ../../secrets/google_cloud_storage.age;
    owner = "immich-rclone";
    group = "immich-rclone";
  };

  users = {
    users.immich-rclone = {
      isSystemUser = true;
      group = "immich-rclone";
      extraGroups = [ "immich" ];
    };
    groups.immich-rclone.members = [ "immich" ];
  };

  systemd.tmpfiles.rules = [ "d /var/lib/immich-cloud 0770 immich immich" ];
  environment.persistence."/nix/persist".directories = [
    {
      directory = "/var/lib/immich-rclone";
      user = "immich-rclone";
      group = "immich-rclone";
      mode = "0700";
    }
  ];

  programs.fuse = {
    enable = true;
    userAllowOther = true;
  };

  systemd.services.immich-rclone = {
    after = [
      "network-online.target"
      "run-wrappers.mount"
    ];
    wants = [ "network-online.target" ];
    requires = [ "run-wrappers.mount" ];
    path = [ "/run/wrappers" ];
    serviceConfig = {
      User = "immich-rclone";
      Type = "notify";
      EnvironmentFile = config.age.secrets.rclone.path;
      StateDirectory = "immich-rclone";
      StateDirectoryMode = "0700";
      ExecStart =
        "${pkgs.rclone}/bin/rclone mount crypt: /var/lib/immich-cloud "
        + lib.cli.toCommandLineShellGNU { } {
          rc = true;
          rc-addr = "127.0.0.1:${toString metricsPort}";
          rc-enable-metrics = true;
          rc-no-auth = true;
          config = rcloneConfig;
          cache-dir = "/var/lib/immich-rclone";
          allow-other = true;
          dir-perms = "0770";
          file-perms = "0660";
          umask = "0000";
          vfs-cache-mode = "full";
          vfs-cache-min-free-space = "10G";
          vfs-cache-max-age = "720d";
          dir-cache-time = "720d";
          poll-interval = 0;
          vfs-write-back = "10m";
          vfs-fast-fingerprint = true;
          no-modtime = true;
          no-update-modtime = true;
          no-update-dir-modtime = true;
          transfers = 1;
          tpslimit = 10;
          tpslimit-burst = 1000;
        };
      # Pre-warm the full mount via GCS flat ListR (1k objects/call) instead of per-subdir
      # ListObjects during nightly Immich integrity walks; run async so Immich doesn't block
      # behind a ~12m startup scan.
      ExecStartPost = "${pkgs.rclone}/bin/rclone rc --url=http://127.0.0.1:${toString metricsPort} vfs/refresh recursive=true _async=true";
      Restart = "on-failure";
      TimeoutStartSec = 60 * 60;
    };
  };

  # Cap GCS download bandwidth for immich-rclone to control egress costs.
  networking.nftables = {
    preCheckRuleset = ''
      sed 's/skuid immich-rclone/skuid nobody/g' -i ruleset.conf
    '';
    tables.ratelimit = {
      name = "ratelimit";
      family = "inet";
      content = ''
        limit lim_gcp {
          rate over 1000 kbytes/second burst 1024 mbytes
        }
        chain immich {
          type filter hook input priority filter; policy accept;
          meta skuid immich-rclone ct direction reply limit name "lim_gcp" jump ratelimit_drop
        }
        chain ratelimit_drop {
          limit rate 1/minute burst 1 packets log prefix "nft-immich-ratelimit: "
          drop
        }
      '';
    };
  };

  services.monitoring = {
    metrics.immich_rclone = metricsPort;
    metricKeepRegex.immich_rclone = "up|rclone_.*|process_(resident_memory_bytes|cpu_seconds_total|open_fds|start_time_seconds)";
    mountpoints = [ "/var/lib/immich-cloud" ];
  };
  networking.allocatedPorts.immich-rclone-metrics = metricsPort;
}
