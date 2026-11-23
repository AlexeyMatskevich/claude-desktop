{
  description = "Claude Desktop for Linux, pinned to Anthropic's signed apt repository";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  # Offered, not imposed. Nix applies these only for a trusted user, and
  # otherwise says it is ignoring them. See the README for setting the
  # substituter in a NixOS configuration instead, which is what most people
  # actually want.
  #
  # This fork's cache has everything it builds, Claude Code included. Upstream's
  # is listed second: the unwrapped app and qemu-cowork are the same
  # derivations there for as long as package.nix and flake.lock agree.
  nixConfig = {
    extra-substituters = [
      "https://claudedesktopcodenixos.cachix.org"
      "https://danielbodart.cachix.org"
    ];
    extra-trusted-public-keys = [
      "claudedesktopcodenixos.cachix.org-1:PpFCsDxEJqjS+Qc08kHmtkzwZthRn2CqXVTKKqkFD+g="
      "danielbodart.cachix.org-1:751qv4GxLFJCThWMEw1WL6kUqY0DpF6oqPqsLKnnEwU="
    ];
  };

  outputs =
    { self, nixpkgs }:
    let
      # Anthropic publishes claude-desktop for amd64 and arm64 Linux only.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;

      # The upstream binary is proprietary, so the flake enables unfree for its
      # own outputs. Consumers who take the overlay instead get their own
      # nixpkgs config, and will need allowUnfree set there.
      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };

      # claude-desktop is the app in an FHS environment, so the Claude Code it
      # downloads for Code mode can run (nix/fhs.nix). claude-desktop-unwrapped
      # is the store-path build inside it, for anyone who would rather use
      # nix-ld. claude-code is the CLI at the version that Desktop pins; in the
      # overlay it takes the place of nixpkgs' claude-code.
      overlay = final: prev: {
        claude-desktop-unwrapped = final.callPackage ./package.nix { };
        claude-desktop = final.callPackage ./nix/fhs.nix { };
        claude-code = final.callPackage ./claude-code/package.nix { };
      };
    in
    {
      overlays.default = overlay;

      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          claude-desktop-unwrapped = pkgs.callPackage ./package.nix { };
          claude-desktop = pkgs.callPackage ./nix/fhs.nix { inherit claude-desktop-unwrapped; };
          claude-code = pkgs.callPackage ./claude-code/package.nix { };
        in
        {
          inherit claude-desktop claude-desktop-unwrapped claude-code;
          inherit (claude-desktop-unwrapped) qemu-cowork;
          default = claude-desktop;
        }
      );

      apps = forAllSystems (system: {
        default = self.apps.${system}.claude-desktop;
        claude-desktop = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${system}.claude-desktop;
          meta.description = "Launch Claude Desktop";
        };
        claude-code = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${system}.claude-code;
          meta.description = "Run Claude Code, at the version Claude Desktop pins";
        };
      });

      nixosModules.default = import ./nix/nixos-module.nix self;

      # `nix flake check` builds these. The package build is the real test:
      # autoPatchelfHook fails the build on any unresolved shared library, so
      # a green check means every dependency Electron links is present.
      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          inherit (self.packages.${system})
            claude-desktop
            claude-desktop-unwrapped
            claude-code
            qemu-cowork
            ;

          # Cowork's helper builds the QEMU command line itself, so a trimmed
          # QEMU that has lost a device only fails when someone starts a
          # session. This boots the helper's exact machine shape under TCG
          # (no KVM in the build sandbox) and asks QEMU over QMP whether every
          # device came up. vhost-vsock is left out: it needs /dev/vhost-vsock,
          # so it is only checked for in `-device help`.
          qemu-cowork-boots = pkgs.callPackage ./nix/qemu-cowork-test.nix {
            claude-desktop = self.packages.${system}.claude-desktop-unwrapped;
            inherit (self.packages.${system}) qemu-cowork;
          };

          # The closure is the point of most of package.nix, so a dependency
          # that quietly drags full QEMU, perl or python back in fails here.
          # The budget covers everything except the app's own store path:
          # that is Anthropic's payload, and a bigger upstream release must
          # not be able to block the hourly update.
          #
          # It is the app's closure that is held to this, not the FHS
          # environment's: that adds a glibc, coreutils and a few tools on
          # purpose, for the binaries the app downloads and runs.
          closure-is-slim =
            let
              app = self.packages.${system}.claude-desktop-unwrapped;
            in
            pkgs.runCommand "claude-desktop-closure-is-slim"
              {
                closure = pkgs.closureInfo { rootPaths = [ app ]; };
                inherit app;
                maxDepsMiB = 500;
              }
              ''
                bad=$(grep -E -- '-(qemu-[0-9]|perl-[0-9]|python3-[0-9]|spidermonkey-|gjs-|systemd-[0-9]|xdg-utils-|pipewire-[0-9]|ffmpeg|gstreamer-)' \
                  "$closure/store-paths" || true)
                if [ -n "$bad" ]; then
                  echo "unwanted paths in the claude-desktop closure:" >&2
                  echo "$bad" >&2
                  exit 1
                fi

                # registration is path, hash, size, deriver, reference count,
                # then that many references, for each path in the closure.
                appBytes=$(awk -v app="$app" '
                  state == 0 { path = $0; state = 1; next }
                  state == 1 { state = 2; next }
                  state == 2 { if (path == app) print $0; state = 3; next }
                  state == 3 { state = 4; next }
                  state == 4 { refs = $0; state = refs > 0 ? 5 : 0; next }
                  state == 5 { if (--refs == 0) state = 0 }
                ' "$closure/registration")

                total=$(( $(cat "$closure/total-nar-size") / 1048576 ))
                deps=$(( ($(cat "$closure/total-nar-size") - appBytes) / 1048576 ))
                echo "closure is $total MiB, of which dependencies are $deps MiB"
                if [ "$deps" -gt "$maxDepsMiB" ]; then
                  echo "dependencies are $deps MiB, over the $maxDepsMiB MiB budget" >&2
                  exit 1
                fi
                echo "$total MiB total, $deps MiB dependencies" >$out
              '';

          # The version in sources.json has to be the version inside the
          # archive, otherwise the flake is pinning a label rather than a
          # release. The .deb's own version string comes from the same build
          # metadata, so this compares against the app's package.json.
          version-matches-package =
            pkgs.runCommand "claude-desktop-version-matches-package"
              {
                nativeBuildInputs = [
                  pkgs.asar
                  pkgs.jq
                ];
              }
              ''
                expected="${self.packages.${system}.claude-desktop-unwrapped.version}"
                # `asar extract-file` writes the file into the working directory
                # rather than to stdout.
                asar extract-file \
                  ${self.packages.${system}.claude-desktop-unwrapped}/lib/claude-desktop/resources/app.asar \
                  package.json
                actual="$(jq -r .version package.json)"
                if [ "$expected" != "$actual" ]; then
                  echo "sources.json says $expected, the packaged app is $actual" >&2
                  exit 1
                fi
                echo "claude-desktop $actual" >$out
              '';

          # The point of packaging claude-code here: the CLI is the build this
          # architecture's Desktop pins, not just one with the same version
          # string. The checksum Desktop embeds is compared, as SRI, with the
          # hash claude-code/sources.json fetches, so a stale or hand-edited
          # sources file fails even when the version label happens to match.
          claude-code-matches-desktop-pin =
            let
              cli = self.packages.${system}.claude-code;
              cliSources = nixpkgs.lib.importJSON ./claude-code/sources.json;
            in
            pkgs.runCommand "claude-code-matches-desktop-pin"
              {
                nativeBuildInputs = [
                  pkgs.asar
                  pkgs.jq
                ];
                platform = cliSources.sources.${system}.platform;
                expectedHash = cliSources.sources.${system}.hash;
                expectedVersion = cli.version;
                expectedDesktop = cliSources.desktopVersion;
                actualDesktop = self.packages.${system}.claude-desktop-unwrapped.version;
              }
              ''
                if [ "$expectedDesktop" != "$actualDesktop" ]; then
                  echo "claude-code/sources.json follows claude-desktop $expectedDesktop, sources.json pins $actualDesktop" >&2
                  echo "run scripts/update-claude-code.sh" >&2
                  exit 1
                fi

                pin="$(bash ${./scripts/claude-code-pin.sh} \
                  ${self.packages.${system}.claude-desktop-unwrapped}/lib/claude-desktop/resources/app.asar)"

                version="$(jq -r .version <<<"$pin")"
                if [ "$version" != "$expectedVersion" ]; then
                  echo "claude-desktop pins claude-code $version, the package is $expectedVersion" >&2
                  exit 1
                fi

                checksum="$(jq -r --arg p "$platform" '.manifest.platforms[$p].checksum // empty' <<<"$pin")"
                hash="sha256-$(printf '%s' "$checksum" | tr a-f A-F | basenc --base16 -d | base64 -w0)"
                if [ "$hash" != "$expectedHash" ]; then
                  echo "claude-desktop embeds $platform checksum $checksum ($hash), the package fetches $expectedHash" >&2
                  exit 1
                fi

                echo "claude-code $version ($platform $hash), pinned by claude-desktop $actualDesktop" >$out
              '';

          # Cowork hardcodes these two paths. Inside the FHS environment they
          # come from its own /usr, so check that they are there and resolve.
          fhs-has-cowork-paths =
            let
              rootfs = self.packages.${system}.claude-desktop.fhsenv;
              firmware =
                if pkgs.stdenv.hostPlatform.isAarch64 then "AAVMF/AAVMF_CODE.fd" else "OVMF/OVMF_CODE_4M.fd";
            in
            pkgs.runCommand "claude-desktop-fhs-has-cowork-paths" { } ''
              for path in usr/share/${firmware} usr/libexec/virtiofsd; do
                if [ ! -e "${rootfs}/$path" ]; then
                  echo "the FHS environment has no /$path" >&2
                  exit 1
                fi
                echo "/$path -> $(readlink -f "${rootfs}/$path")"
              done >$out
            '';

          # Evaluation only, not a build: enough to catch an option this module
          # sets that nixpkgs has since renamed or removed, or an assertion the
          # combination trips, without standing up a whole system.
          #
          # unsafeDiscardStringContext is what keeps it that way. Interpolating
          # a drvPath with its context intact makes the toplevel an input of
          # this derivation, and `nix flake check` would go and build a NixOS
          # system.
          nixos-module = pkgs.runCommand "claude-desktop-nixos-module" { } ''
            echo ${
              builtins.unsafeDiscardStringContext
                (nixpkgs.lib.nixosSystem {
                  modules = [
                    self.nixosModules.default
                    {
                      nixpkgs.hostPlatform = system;
                      boot.loader.grub.devices = [ "/dev/null" ];
                      fileSystems."/" = {
                        device = "/dev/null";
                        fsType = "ext4";
                      };
                      system.stateVersion = "26.05";
                      users.users.tester.isNormalUser = true;
                      services.desktopManager.gnome.enable = true;
                      programs.claude-desktop = {
                        enable = true;
                        cowork = {
                          enable = true;
                          users = [ "tester" ];
                        };
                      };
                    }
                  ];
                }).config.system.build.toplevel.drvPath
            } >$out
          '';

          shellcheck =
            pkgs.runCommand "claude-desktop-shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; }
              ''
                shellcheck ${./scripts/update.sh} ${./scripts/update-claude-code.sh} ${./scripts/claude-code-pin.sh}
                touch $out
              '';
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              asar
              curl
              dpkg
              gnupg
              jq
              nixfmt
              shellcheck
            ];
          };
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt);
    };
}
