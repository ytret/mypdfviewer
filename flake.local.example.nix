{ pkgs, system }:
{
  # Copy to flake.local.nix for optional, untracked developer tools.
  packages = [ pkgs.git ];
  shellHook = "";
}
