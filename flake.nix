{
  description = "My PDF Viewer development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system: f system (import nixpkgs { inherit system; })
        );
    in
    {
      devShells = forAllSystems (
        system:
        pkgs:
        let
          localDevShell =
            if builtins.pathExists ./flake.local.nix then
              import ./flake.local.nix { inherit pkgs system; }
            else
              { };
        in
        {
          default = pkgs.mkShell {
            nativeBuildInputs = [
              pkgs.cmake
              pkgs.ninja
              pkgs.pkg-config
              pkgs.qt6.wrapQtAppsHook
            ];
            buildInputs = [ pkgs.qt6.qtbase ]
              ++ pkgs.lib.optionals pkgs.stdenv.isDarwin [ pkgs.apple-sdk_15 ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.qt6.qtwebengine ];
            packages = [ pkgs.clang-tools ] ++ (localDevShell.packages or [ ]);
            dontWrapQtApps = true;

            shellHook = ''
              echo "My PDF Viewer dev shell"
              echo "  configure: cmake -S . -B build -G Ninja"
              echo "  build:     cmake --build build"
              echo "  run:       ${if pkgs.stdenv.isDarwin then "./build/mypdfviewer.app/Contents/MacOS/mypdfviewer" else "./build/mypdfviewer"} [file.pdf]"
              ${localDevShell.shellHook or ""}
            '';
          };
        }
      );
    };
}
