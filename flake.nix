{
  description = "roBrowserLegacy RemoteClient (Zig)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: rec {
        default = robrowser-remoteclient;
        robrowser-remoteclient = pkgs.stdenv.mkDerivation {
          pname = "robrowser-remoteclient";
          version = "0.1.0";
          src = ./.;
          nativeBuildInputs = [ pkgs.zig_0_16 ];
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            zig_0_16
            zls
          ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);
    };
}
