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
        m = builtins.match "https?://127\\.0\\.0\\.1:([0-9]+)(/.*)?" url;
      in
      if m == null then null else lib.toInt (builtins.elemAt m 0);

  isNonCanonicalLoopbackUrl =
    url: url != null && builtins.match "https?://(localhost|\\[::1])(:[0-9]+)?(/.*)?" url != null;

  isNonCanonicalLoopbackPortSpec = spec: builtins.match "(localhost|\\[::1]):.*" spec != null;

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
  nginxProxyUrls = lib.concatMap (
    vhost: map (loc: loc.proxyPass or null) (builtins.attrValues vhost.locations)
  ) (builtins.attrValues config.services.nginx.virtualHosts);
  webhookTargetUrls = builtins.attrValues config.services.webhooks.hooks;
  containerPortSpecs = lib.concatMap (c: c.ports) (
    builtins.attrValues config.services.rootlessContainers
  );

  nginxProxyPorts = lib.filter (p: p != null) (map parseLoopbackUrlPort nginxProxyUrls);
  webhookTargetPorts = lib.filter (p: p != null) (map parseLoopbackUrlPort webhookTargetUrls);
  monitoringPorts = builtins.attrValues config.services.monitoring.metrics;

  nonCanonicalLoopbackRefs =
    (lib.filter isNonCanonicalLoopbackUrl (nginxProxyUrls ++ webhookTargetUrls))
    ++ (lib.filter isNonCanonicalLoopbackPortSpec containerPortSpecs);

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
      {
        assertion = nonCanonicalLoopbackRefs == [ ];
        message = "Non-canonical loopback addresses (use 127.0.0.1 instead of localhost or [::1]): ${builtins.toJSON nonCanonicalLoopbackRefs}";
      }
    ];
  };
}
