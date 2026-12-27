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

      pythonPackages = ps: [
        ps.cyclopts
        ps.filelock
        ps.httpx
        ps.plumbum
        ps.psycopg
        ps.pydantic
        ps.pytest
      ];
      pythonTestEnv = pkgs.python3.withPackages pythonPackages;
      pythonDevEnv = pkgs.python3.withPackages (ps: pythonPackages ps ++ [ ps.pip ]);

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

      devEnv = pkgs.buildEnv {
        name = "fv2-dev-env";
        paths = [
          pkgs.basedpyright
          pkgs.nixd
          pkgs.nixfmt
          pkgs.pre-commit
          pkgs.rage
          pkgs.ruff
          pkgs.uv
          pythonDevEnv
          treefmtWrapped
        ];
      };
    in
    {
      nixosConfigurations.fv2 = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = inputs;
        modules = [ ./system ];
      };

      packages.${system} = {
        dev-env = devEnv;
      };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [ devEnv ];
        shellHook = ''
          if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
            pre-commit install >/dev/null
          fi
        '';
      };

      checks.${system} = import ./tests {
        inherit
          self
          pkgs
          nixpkgs
          pythonTestEnv
          treefmtWrapped
          ;
      };
      formatter.${system} = treefmtWrapped;
    };
}
