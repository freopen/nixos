{
  agenix,
  config,
  impermanence,
  lib,
  ...
}:
{
  imports = [
    agenix.nixosModules.default
    impermanence.nixosModules.impermanence
    ../modules
    ../services
    ./hardware.nix
    ./nix.nix
    ./shell.nix
  ];

  networking.hostName = "fv2";
  time.timeZone = "UTC";
  system.stateVersion = "22.05";

  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };
  services.journald.settings.Journal.SystemMaxUse = "1G";

  services.openssh = {
    enable = true;
    hostKeys = [
      {
        path = "/nix/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };
  networking.allocatedPorts.sshd = builtins.head config.services.openssh.ports;

  # Single source of truth: all keys in secrets/recipients except the host key itself.
  users.users.root.openssh.authorizedKeys.keys = builtins.filter (
    k: k != "" && !(lib.hasSuffix " root@fv2" k)
  ) (lib.splitString "\n" (builtins.readFile ../secrets/recipients));

  environment.persistence."/nix/persist" = {
    directories = [
      "/var/lib/nixos"
      "/var/lib/systemd/coredump"
      "/var/lib/systemd/timers"
      "/root"
    ];
    files = [ "/etc/machine-id" ];
  };
}
