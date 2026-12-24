{ modulesPath, ... }:
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  services.qemuGuest.enable = true;

  boot.loader.grub = {
    enable = true;
    device = "/dev/vda";
  };

  fileSystems."/" = {
    device = "none";
    fsType = "tmpfs";
    options = [
      "defaults"
      "size=50%"
      "mode=755"
    ];
  };
  fileSystems."/nix" = {
    device = "/dev/disk/by-label/NIXOS";
    fsType = "ext4";
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/BOOT";
    fsType = "vfat";
  };
  swapDevices = [
    {
      device = "/nix/swapfile";
      size = 32 * 1024;
    }
  ];

  networking = {
    useNetworkd = true;
    nftables = {
      enable = true;
      # stateVersion < 23.11 defaults flushRuleset to true; keep false to avoid wiping Podman tables.
      flushRuleset = false;
    };
    interfaces.ens3.ipv4 = {
      addresses = [
        {
          address = "152.53.102.232";
          prefixLength = 22;
        }
      ];
      routes = [
        {
          address = "0.0.0.0";
          prefixLength = 0;
          via = "152.53.100.1";
        }
      ];
    };
    interfaces.ens3.ipv6 = {
      addresses = [
        {
          address = "2a0a:4cc0:80:20f5::1";
          prefixLength = 64;
        }
      ];
      routes = [
        {
          address = "::";
          prefixLength = 0;
          via = "fe80::1";
        }
      ];
    };
    nameservers = [
      "1.1.1.1"
      "1.0.0.1"
      "2606:4700:4700::1111"
      "2606:4700:4700::1001"
    ];
  };
}
