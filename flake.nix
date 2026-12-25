{
  description = "Freopen's NixOS config.";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    impermanence.url = "github:nix-community/impermanence";
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    chess_erdos = {
      url = "github:freopen/chess-erdos";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      ...
    }@inputs:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      helpers = import ./lib { inherit pkgs; };

      deployRemote = helpers.mkPythonApp {
        name = "deploy-remote";
        src = ./scripts/deploy_remote.py;
        runtimeInputs = [
          pkgs.less
          pkgs.nix-diff
        ];
      };

      treefmtWrapped = pkgs.symlinkJoin {
        name = "treefmt-wrapped";
        paths = [ pkgs.treefmt ];
        nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
        postBuild = ''
          wrapProgram $out/bin/treefmt \
            --prefix PATH : ${
              lib.makeBinPath [
                pkgs.nixfmt
                pkgs.ruff
              ]
            }
        '';
        meta.mainProgram = "treefmt";
      };
    in
    {
      nixosConfigurations.fv2 = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = inputs;
        modules = [ ./system ];
      };

      packages.${system}.deploy-remote = deployRemote;
      apps.${system}.deploy-remote = {
        type = "app";
        program = lib.getExe deployRemote;
        meta.description = "Build, diff, confirm, and apply fv2 NixOS configuration";
      };

      checks.${system} = import ./tests {
        inherit
          self
          pkgs
          nixpkgs
          treefmtWrapped
          ;
      };
      formatter.${system} = treefmtWrapped;
    };
}
