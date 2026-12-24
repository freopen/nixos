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
    in
    {
      nixosConfigurations.fv2 = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = inputs;
        modules = [ ./system ];
      };

      packages.${system}.fzf-preview = pkgs.callPackage ./pkgs/fzf-preview.nix { };
      checks.${system} = import ./tests { inherit self pkgs nixpkgs; };
      formatter.${system} = pkgs.nixfmt;
    };
}
