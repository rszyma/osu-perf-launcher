{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nixpkgs-mesa-pin.url = "github:NixOS/nixpkgs/0239e8531fa85b5e6c75eb4bac462c20a9aae230"; # (2026-12-01) Pin mesa so it doesn't get rebuilt that often.

    alsaforce.url = "github:rszyma/alsaforce";
    alsaforce.inputs.nixpkgs.follows = "nixpkgs";

    osu-with-patches.url = "github:rszyma/osu/perf-patches";
    osu-with-patches.flake = false;

    osu-framework-with-patches.url = "github:rszyma/osu-framework/perf-patches";
    osu-framework-with-patches.flake = false;

    lazer-tracking.url = "github:rszyma/lazer-tracking";
    lazer-tracking.inputs.nixpkgs.follows = "nixpkgs";

    # Composites late, and reports its deadline and the times of its frames.
    niri.url = "github:rszyma/niri?ref=max-render-time+adaptive";
    niri.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{ self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: inputs.nixpkgs.lib.getName pkg == "osu-lazer";
      };
      # The glibc and the gcc of the nixpkgs in flake.lock, or null when another one is used instead.
      lockedVersions =
        let
          lock = (builtins.fromJSON (builtins.readFile ./flake.lock)).nodes;
          isLocked = inputs.nixpkgs.narHash == lock.${lock.root.inputs.nixpkgs}.locked.narHash;
        in
        if isLocked then
          {
            glibc = pkgs.glibc.version;
            gcc = pkgs.stdenv.cc.cc.version;
          }
        else
          null;
      # Mesa from the pinned nixpkgs with the picked fixes:
      # mesa-fix-<trim-scanout|trim|scanout|none>. "none" is stock Mesa of the same version, the
      # baseline to measure the fixes against. Each takes 5 to 20 minutes to compile.
      mesaFixes =
        let
          inherit (inputs.nixpkgs) lib;
          inherit (inputs.nixpkgs-mesa-pin.legacyPackages.${system}) mesa;
          fixes = {
            trim-scanout = { };
            trim.scanoutFix = false;
            scanout.trimFix = false;
            none = {
              trimFix = false;
              scanoutFix = false;
            };
          };
        in
        lib.mapAttrs' (
          name: args:
          lib.nameValuePair "mesa-fix-${name}" (
            pkgs.callPackage ./nix/pkgs/mesa-with-fix/package.nix ({ inherit mesa; } // args)
          )
        ) fixes;
      launcherFor = system: rec {
        default = osu-perf;

        # The launcher: picks how to build osu and its latency settings on one screen, then
        # builds osu from the parts below (with the system's nix) and runs it.
        # `osu-perf doctor` checks the system and a running osu instead.
        osu-perf = inputs.nixpkgs.legacyPackages.${system}.callPackage ./nix/pkgs/osu-perf/package.nix {
          inherit (inputs.alsaforce.packages.${system}) alsaforce;
          flake = "path:${self}";
          inherit lockedVersions;
        };
        doctor = osu-perf.doctor;
        # `osu-perf doctor` gets these only when they are needed, for --live and --watch.
        inherit (osu-perf) live;
        inherit (inputs.nixpkgs.legacyPackages.${system}) bpftrace;
      };
    in
    {
      # Only for `osu-perf doctor`, for example on a Raspberry Pi: osu itself is built for x86_64 only.
      packages.aarch64-linux = launcherFor "aarch64-linux";

      packages.${system} =
        launcherFor system
        // {
          # The launcher in the patched niri, to run from a TTY console. niri compiles in some minutes.
          tty = pkgs.callPackage ./nix/pkgs/osu-perf-compositor/package.nix {
            inherit (inputs.niri.packages.${system}) niri;
            inherit (self.packages.${system}) osu-perf;
            flake = "path:${self}";
          };

          # osu!lazer built from the osu and osu-framework branches with the latency patches.
          # No online functionality due to build from source. Compiles in 1-2 minutes.
          osu-source = pkgs.callPackage ./nix/pkgs/osu-lazer-source-patched/package.nix {
            osuSrc = inputs.osu-with-patches;
            osuFrameworkSrc = inputs.osu-framework-with-patches;
          };
          # The stock release, for comparison.
          osu-release = inputs.lazer-tracking.packages.${system}.lazer;

          # The graphics driver for systems without /run/opengl-driver, which is all but NixOS.
          inherit (pkgs) mesa;
        }
        // mesaFixes;

      checks.${system} = {
        menu =
          pkgs.runCommand "osu-perf-menu-test"
            {
              nativeBuildInputs = [
                (pkgs.python3.withPackages (p: [ p.pyte ]))
                pkgs.gitMinimal
              ];
            }
            ''
              python3 ${./tests/menu.py} ${self.packages.${system}.osu-perf}/bin/osu-perf | tee $out
            '';

        # The checks of the doctor on made-up systems, and that the packaged one starts.
        doctor = pkgs.runCommand "osu-perf-doctor-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
          python3 -B ${./tests/doctor.py} ${./nix/pkgs/osu-perf/doctor.py}
          ${self.packages.${system}.doctor}/bin/osu-perf-doctor --json >$out
          python3 -m json.tool $out
          ! python3 -B ${./nix/pkgs/osu-perf/doctor.py} --live 2>error
          grep -q 'needs programs which come with Nix' error
        '';

        # In a VM with an emulated sound card.
        card = pkgs.testers.runNixOSTest (
          import ./tests/card.nix { inherit (self.packages.${system}) osu-perf; }
        );

        # The links between the README and the docs, with their #headings and pictures. Links to
        # other sites are not checked, as a build has no network.
        links =
          pkgs.runCommand "osu-perf-links-test"
            {
              nativeBuildInputs = [
                pkgs.lychee
                pkgs.cacert # lychee does not start without certificates
              ];
            }
            ''
              cd ${self}
              lychee --offline --include-fragments --no-progress README.md docs/*.md | tee $out
            '';
      };
    };
}
