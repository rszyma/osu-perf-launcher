{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nixpkgs-mesa-pin.url = "github:NixOS/nixpkgs/0239e8531fa85b5e6c75eb4bac462c20a9aae230"; # (2026-12-01) Pin mesa so it doesn't get rebuilt that often.

    alsaforce.url = "github:rszyma/alsaforce";
    alsaforce.inputs.nixpkgs.follows = "nixpkgs";

    osu-with-patches.url = "github:rszyma/osu/llm-perf-patches";
    osu-with-patches.flake = false;

    osu-framework-with-patches.url = "github:rszyma/osu-framework/llm-perf-patches";
    osu-framework-with-patches.flake = false;

    lazer-tracking.url = "github:rszyma/lazer-tracking";
    lazer-tracking.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{ ... }:
    let
      system = "x86_64-linux";
      pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: inputs.nixpkgs.lib.getName pkg == "osu-lazer";
      };
      wrapWithMesaFix =
        pkg:
        pkgs.callPackage ./nix/pkgs/wrap-with-mesa-fix/package.nix {
          inherit pkg;
          inherit (inputs.nixpkgs-mesa-pin.legacyPackages.${system}) mesa;
        };
      wrapWithParamPicker =
        pkg:
        pkgs.callPackage ./nix/pkgs/wrap-with-param-picker/package.nix {
          inherit pkg;
          inherit (inputs.alsaforce.packages.${system}) alsaforce;
        };
    in
    {
      packages.${system} = rec {
        default = launcher;

        # Modified osu!lazer with performance patches.
        # No online functionality due to build from source.
        # Compiles pretty quickly - 1-2 minutes max.
        osu-lazer-source-patched = pkgs.callPackage ./nix/pkgs/osu-lazer-source-patched/package.nix {
          osuSrc = inputs.osu-with-patches;
          osuFrameworkSrc = inputs.osu-framework-with-patches;
        };

        # Patched osu with param picker pre-launch.
        launcher = wrapWithParamPicker osu-lazer-source-patched;

        # Checks the system and a running osu for settings which affect latency.
        # Also: ./result/bin/* doctor
        doctor = launcher.doctor;

        # The launcher like the above, but additionally with a fix for 1-frame
        # microstutters (up to 16ms, depending on refresh rate), which happen specifically
        # when all of the following criteria are met:
        # - wayland compositor with direct scanout
        # - compositor which that leaves little time before each vblank (with a JIT rendering, e.g.
        #  Mutter's "dynamic max render time", KWin's latency setting.)
        # - AMD GPU + Mesa + EGL (openGL)
        # - a frame limiter well above the refresh rate (higher == worse)
        # It takes a while to compile: 5 to 20 minutes depending on CPU.
        launcher-with-mesa-fix = wrapWithMesaFix launcher;

        # Stock osu for comparison. From the pickers only the freq/period/buffer options work.
        stock-osu-lazer = wrapWithParamPicker inputs.lazer-tracking.packages.${system}.lazer;
        stock-osu-lazer-with-mesa-fix = wrapWithMesaFix (stock-osu-lazer);
      };
    };
}
