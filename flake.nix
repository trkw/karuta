{
  description = "Karuta development shell and Nix checks";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  # The Swift toolchain and the macOS SDK come from Apple's Command Line Tools (SwiftUI's macros need
  # SDK 26), and signing and notarization stay with Apple's tools, so the dev shell only adds the other
  # tools and the Swift build and checks stay in the Build workflow (make app / make test on macOS).
  # The flake checks cover what runs without Apple's tools: formatting, shellcheck and Info.plist.
  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # x86_64-linux is for the Nix CI runners; the dev shell is Apple silicon only (nixpkgs 26.11
      # dropped x86_64-darwin).
      systems = [
        "aarch64-darwin"
        "x86_64-linux"
      ];

      imports = [ inputs.treefmt-nix.flakeModule ];

      perSystem =
        {
          config,
          lib,
          pkgs,
          system,
          ...
        }:
        let
          inherit (lib) fileset;

          # Each check sees only the files it reads, so a change elsewhere (Swift sources, README,
          # docs/, .github/) keeps every check's derivation path and the CI reuses the cached result.
          mkSource =
            files:
            fileset.toSource {
              root = ./.;
              fileset = fileset.unions files;
            };

          nixFiles = fileset.fileFilter (file: file.hasExt "nix") ./.;
          shellScripts = fileset.fileFilter (file: file.hasExt "sh") ./scripts;

          mkCheck =
            name: src: nativeBuildInputs: script:
            pkgs.runCommandLocal "karuta-${name}" { inherit src nativeBuildInputs; } ''
              cd "$src"
              ${script}
              touch "$out"
            '';

          devShell = pkgs.mkShellNoCC {
            packages = [
              pkgs.gh
              pkgs.jq
              pkgs.shellcheck
              # make icon (scripts/make-icns.sh): rsvg-convert renders the SVG, pngquant makes the PNGs smaller
              pkgs.librsvg
              pkgs.pngquant
            ];
            shellHook = ''
              # Swift is Apple's (/usr/bin/swift; this shell adds no compiler). Use the SDK 26 of the Command
              # Line Tools when there is no Xcode. Don't let a Nix SDK setting leak in.
              unset DEVELOPER_DIR
              if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
                echo "karuta: install the Command Line Tools first (xcode-select --install)" >&2
              elif [ "$(/usr/bin/xcode-select -p)" = /Library/Developer/CommandLineTools ]; then
                sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
                if [ -d "$sdk" ]; then
                  export SDKROOT="$sdk"
                else
                  echo "karuta: SDK 26 is missing from the Command Line Tools; SwiftUI's macros won't build" >&2
                fi
              fi
            '';
          };
          isDarwin = system == "aarch64-darwin";
        in
        {
          devShells = lib.optionalAttrs isDarwin { default = devShell; };

          # `nix fmt` runs treefmt (nixfmt).
          treefmt = {
            flakeCheck = false; # replaced by checks.fmt, which only sees the .nix files
            projectRootFile = "flake.nix";
            programs.nixfmt.enable = true;
          };

          checks = {
            # nixfmt --check over the .nix files
            fmt = config.treefmt.build.check (mkSource [ nixFiles ]);

            # shellcheck over scripts/*.sh (sourced files are followed relative to each script)
            lint = mkCheck "lint" (mkSource [ shellScripts ]) [ pkgs.shellcheck ] ''
              shellcheck -x -P SCRIPTDIR scripts/*.sh
            '';

            # Support/Info.plist parses as a property list and has the keys the Makefile and the
            # release rely on (make app sets CFBundleShortVersionString from it).
            plist = mkCheck "plist" (mkSource [ ./Support/Info.plist ]) [ pkgs.python3Minimal ] ''
              python3 - Support/Info.plist <<'EOF'
              import plistlib, sys
              with open(sys.argv[1], "rb") as f:
                  plist = plistlib.load(f)
              required = ["CFBundleExecutable", "CFBundleIdentifier", "CFBundleShortVersionString"]
              missing = [key for key in required if not plist.get(key)]
              if missing:
                  sys.exit(f"Support/Info.plist: missing {', '.join(missing)}")
              print(f"Info.plist: {plist['CFBundleIdentifier']} {plist['CFBundleShortVersionString']}")
              EOF
            '';
          }
          // lib.optionalAttrs isDarwin {
            # the dev shell builds (its packages are cached, so this is cheap)
            inherit devShell;
          };
        };
    };
}
