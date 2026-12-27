{ config, ... }:
{
  age.secrets = {
    backup-password = {
      file = ../secrets/backup_password.age;
      owner = "backup";
      group = "backup";
    };
    backup-rclone = {
      file = ../secrets/backup_rclone.age;
      owner = "backup";
      group = "backup";
    };
  };

  services.backup = {
    enable = true;
    passwordFile = config.age.secrets.backup-password.path;
    rcloneConfigFile = config.age.secrets.backup-rclone.path;
    # Encrypted secrets/backup_rclone.age defines rclone alias remotes ([r2-repo], [b2-repo])
    # matching these destinations, and sets `hard_delete = true` on [b2] so `restic forget --prune`
    # reclaims B2 storage.
    destinations = {
      r2 = "rclone:r2-repo:";
      b2 = "rclone:b2-repo:";
    };
  };
}
