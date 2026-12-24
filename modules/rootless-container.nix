{
  config,
  lib,
  ...
}:
let
  cfg = config.services.rootlessContainers;

  containerSubmodule = lib.types.submodule {
    options = {
      image = lib.mkOption {
        type = lib.types.str;
        description = "OCI container image reference.";
      };
      entrypoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional entrypoint override.";
      };
      workdir = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional working directory inside the container.";
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Environment variables passed to the container.";
      };
      ports = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Port mappings in Podman format.";
      };
      volumes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Volume mounts in Podman format.";
      };
      containerUid = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        description = "Fixed UID inside the image (e.g. 65532 for distroless nonroot). Maps the host user to this UID via --userns=keep-id.";
      };
      containerGid = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        description = "Fixed GID inside the image. Defaults to containerUid when containerUid is set.";
      };
      extraOptions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional flags passed to podman run.";
      };
      restartTriggers = lib.mkOption {
        type = lib.types.listOf lib.types.anything;
        default = [ ];
        description = "Triggers that cause the container systemd unit to restart on switch.";
      };
    };
  };

  parseHostPort =
    spec:
    let
      parts = lib.splitString ":" spec;
    in
    lib.toInt (builtins.elemAt parts (builtins.length parts - 2));

  usernsOption =
    c:
    if c.containerUid == null then
      "--userns=keep-id"
    else
      let
        gid = if c.containerGid != null then c.containerGid else c.containerUid;
      in
      "--userns=keep-id:uid=${toString c.containerUid},gid=${toString gid}";
in
{
  options.services.rootlessContainers = lib.mkOption {
    type = lib.types.attrsOf containerSubmodule;
    default = { };
    description = "Rootless Podman OCI containers with dedicated system users, persistence, and restart limits.";
  };

  config = lib.mkIf (cfg != { }) {
    assertions = [
      {
        assertion = !config.networking.nftables.enable || !config.networking.nftables.flushRuleset;
        message = "networking.nftables.flushRuleset must be false when rootless Podman containers are enabled (flushing wipes Podman tables).";
      }
    ];

    virtualisation.podman = {
      enable = true;
      autoPrune.enable = true;
    };

    networking.allocatedPorts = lib.concatMapAttrs (
      name: c:
      if builtins.length c.ports == 1 then
        { ${name} = parseHostPort (builtins.head c.ports); }
      else
        lib.listToAttrs (
          lib.imap0 (i: spec: lib.nameValuePair "${name}-${toString i}" (parseHostPort spec)) c.ports
        )
    ) cfg;

    users.groups = lib.mapAttrs (_: _: { }) cfg;
    users.users = lib.mapAttrs (name: _: {
      isSystemUser = true;
      createHome = true;
      home = "/var/lib/${name}";
      autoSubUidGidRange = true;
      group = name;
      linger = true;
    }) cfg;

    environment.persistence."/nix/persist".directories = lib.mapAttrsToList (name: _: {
      directory = "/var/lib/${name}";
      user = name;
      group = name;
      mode = "0750";
    }) cfg;

    virtualisation.oci-containers.containers = lib.mapAttrs (
      name: c:
      {
        inherit (c)
          image
          environment
          ports
          volumes
          ;
        pull = "newer";
        podman.user = name;
        extraOptions = [ (usernsOption c) ] ++ c.extraOptions;
      }
      // lib.optionalAttrs (c.entrypoint != null) { inherit (c) entrypoint; }
      // lib.optionalAttrs (c.workdir != null) { inherit (c) workdir; }
    ) cfg;

    systemd.services = lib.mapAttrs' (
      name: c:
      lib.nameValuePair "podman-${name}" {
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        inherit (c) restartTriggers;
        unitConfig = {
          StartLimitBurst = 3;
          StartLimitIntervalSec = 60 * 60;
        };
        serviceConfig.RestartSec = 10;
      }
    ) cfg;
  };
}
