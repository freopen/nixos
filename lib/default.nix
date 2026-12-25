{ pkgs }:
{
  mkPythonApp = pkgs.callPackage ./python-script.nix { };
}
