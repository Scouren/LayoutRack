{
  description = "LayoutRack: physical-verification rule decks translated between tools (Zig 0.18.0-dev)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    zig-overlay.url = "github:mitchellh/zig-overlay";
    zig-overlay.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      nixpkgs,
      flake-utils,
      zig-overlay,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        # Schemify's, SpiceRack's and Secular's Zig, 0.18.0-dev.1151 (build.zig.zon minimum_zig_version).
        zig = zig-overlay.packages.${system}."master-2026-11-14";
      in
      {
        devShells = rec {
          default = pkgs.mkShell {
            packages = [
              zig
              pkgs.python3
            ];
            shellHook = ''export ZIG_GLOBAL_CACHE_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/zig-${builtins.baseNameOf zig}"'';
          };
          # `nix develop .#check`: the open tools, to check a translation by running both decks.
          check = pkgs.mkShell {
            inputsFrom = [ default ];
            packages = [
              pkgs.magic-vlsi
              pkgs.netgen-vlsi
              pkgs.klayout
            ];
            inherit (default) shellHook;
          };
        };
      }
    );
}
