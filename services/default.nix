{
  imports = [
    ./backup.nix
    ./chess-erdos.nix
    ./fishnet.nix
    ./ghost.nix
    ./immich
    ./nginx.nix
    ./sat-tracker.nix
    ./xray.nix
  ];

  services.monitoring.enable = true;
}
