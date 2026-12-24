{
  config,
  lib,
  ...
}:
let
  cfg = config.networking.allocatedPorts;

  parseLoopbackUrlPort =
    url:
    if url == null then
      null
    else
      let
        m = builtins.match "https?://(127\\.0\\.0\\.1|localhost):([0-9]+)(/.*)?" url;
      in
      if m == null then null else lib.toInt (builtins.elemAt m 1);

  portValues = builtins.attrValues cfg;

  duplicatePorts = lib.filterAttrs (_: names: builtins.length names > 1) (
    lib.foldlAttrs (
      acc: name: port:
      let
        key = toString port;
      in
      acc // { ${key} = (acc.${key} or [ ]) ++ [ name ]; }
    ) { } cfg
  );

  nginxListenPorts = map (l: l.port) config.services.nginx.defaultListen;
  nginxProxyPorts = lib.filter (p: p != null) (
    lib.concatMap (
      vhost: map (loc: parseLoopbackUrlPort (loc.proxyPass or null)) (builtins.attrValues vhost.locations)
    ) (builtins.attrValues config.services.nginx.virtualHosts)
  );
  webhookTargetPorts = lib.filter (p: p != null) (
    map parseLoopbackUrlPort (builtins.attrValues config.services.webhooks.hooks)
  );
  monitoringPorts = builtins.attrValues config.services.monitoring.metrics;

  referencedPorts = lib.unique (
    nginxListenPorts ++ nginxProxyPorts ++ webhookTargetPorts ++ monitoringPorts
  );
  unregisteredPorts = lib.filter (p: !(builtins.elem p portValues)) referencedPorts;
in
{
  options.networking.allocatedPorts = lib.mkOption {
    type = lib.types.attrsOf lib.types.port;
    default = { };
    description = "Registry of TCP ports listened on by services on this host, checked for collisions and unregistered references.";
  };

  config = {
    assertions = [
      {
        assertion = duplicatePorts == { };
        message = "Port collision in networking.allocatedPorts: ${builtins.toJSON duplicatePorts}";
      }
      {
        assertion = unregisteredPorts == [ ];
        message = "Referenced loopback/nginx ports missing from networking.allocatedPorts: ${builtins.toJSON unregisteredPorts}";
      }
    ];
  };
}
