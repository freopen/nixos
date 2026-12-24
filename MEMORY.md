# Project Memory

<!-- Non-deducible facts, tried-and-discarded approaches, and external constraints.
     Keep concise (<120 lines), grouped by topic; edit or delete in place rather than appending. -->

## External Secret Coupling

- `secrets/xray.age` configures Xray to own IPv4 `:443` and forward non-Xray TLS traffic via PROXY protocol to `127.0.0.1:8443`; keep `nginxProxyPort` in `services/xray.nix` aligned with the encrypted config.
