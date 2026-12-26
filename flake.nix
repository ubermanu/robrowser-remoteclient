{
  description = "roBrowserLegacy RemoteClient (Blood)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      bloodVersion = "0.0.24";
      archives = {
        x86_64-linux = {
          host = "linux-x86_64";
          sha256 = "e17a873659d8efbc8b772a50fdfda5d4caa34918f03d69b7bbc519028aceda94";
        };
        aarch64-linux = {
          host = "linux-arm64";
          sha256 = "668b100fa33ad18a6ecd06977bf758c0c24eccdcdf2ea8f813d37d83c7f483d9";
        };
        aarch64-darwin = {
          host = "macos-arm64";
          sha256 = "092cfc0b1a1b47b59e237d0ccf419a0c39ccc57e2f88b348fea947490574fac7";
        };
      };
      forAllSystems = f: nixpkgs.lib.mapAttrs (system: _: f nixpkgs.legacyPackages.${system}) archives;

      bloodFor = pkgs:
        let
          archive = archives.${pkgs.stdenv.hostPlatform.system};
          compiler = pkgs.stdenvNoCC.mkDerivation {
            pname = "blood-compiler";
            version = bloodVersion;
            src = pkgs.fetchurl {
              url = "https://github.com/anomalyco/blood/releases/download/v${bloodVersion}/blood-${bloodVersion}-${archive.host}.tar.gz";
              inherit (archive) sha256;
            };
            sourceRoot = ".";
            nativeBuildInputs = pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.autoPatchelfHook;
            dontStrip = true;
            installPhase = "install -D blood -t $out/bin";
          };
          # The std-store in the archive only loads with the exact binary beside
          # it, and patching changes that binary
          stdStore = pkgs.stdenvNoCC.mkDerivation {
            pname = "blood-std-store";
            version = bloodVersion;
            src = pkgs.fetchFromGitHub {
              owner = "anomalyco";
              repo = "blood";
              rev = "v${bloodVersion}";
              hash = "sha256-iLFovwUeOrIohBL1ucCvyhvwCU0q/QbEeVhTmy5f83M=";
            };
            nativeBuildInputs = [ compiler pkgs.clang ];
            buildPhase = "HOME=$TMPDIR BLOOD_CC=clang blood build --std-store $out";
            dontInstall = true;
            dontFixup = true;
          };
        in
        pkgs.runCommand "blood-${bloodVersion}" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
          makeWrapper ${compiler}/bin/blood $out/bin/blood \
            --set-default BLOOD_CC ${pkgs.clang}/bin/clang \
            --set-default BLOOD_STD_STORE ${stdStore}
        '';
    in
    {
      packages = forAllSystems (pkgs:
        let
          blood = bloodFor pkgs;
          dependencies = pkgs.stdenvNoCC.mkDerivation {
            name = "robrowser-remoteclient-dependencies";
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [ ./package.blood ./package.lock ];
            };
            nativeBuildInputs = [ blood pkgs.cacert pkgs.git ];
            # The clone isn't reproducible, and an offline build doesn't need it
            buildPhase = ''
              export HOME=$TMPDIR BLOOD_PKG_CACHE=$TMPDIR/pkgs
              blood pkg fetch
              rm -rf $BLOOD_PKG_CACHE/git
              cp -r $BLOOD_PKG_CACHE $out
            '';
            dontInstall = true;
            dontFixup = true;
            outputHashMode = "recursive";
            outputHash = "sha256-lVlJmzZpAGBZEQCd3/lm4XL4rVP60e0rlK16a8tiWAY=";
          };
        in
        rec {
          default = robrowser-remoteclient;
          robrowser-remoteclient = pkgs.stdenv.mkDerivation {
            pname = "robrowser-remoteclient";
            version = "0.1.0";
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [ ./package.blood ./package.lock ./src ];
            };
            nativeBuildInputs = [ blood ];
            env.BLOOD_CPU = "generic";
            buildPhase = ''
              export HOME=$TMPDIR BLOOD_OFFLINE=1 BLOOD_PKG_CACHE=$TMPDIR/pkgs
              cp -r --no-preserve=mode ${dependencies} $BLOOD_PKG_CACHE
              blood build -o robrowser-remoteclient
            '';
            doCheck = true;
            checkPhase = "blood test";
            installPhase = "install -D robrowser-remoteclient -t $out/bin";
          };
        });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [ (bloodFor pkgs) ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);
    };
}
