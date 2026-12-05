{
  inputs = {
    # Try `--override-input nixpkgs nixpkgs` if the build fails.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    alsaforce.url = "github:rszyma/alsaforce";
    alsaforce.inputs.nixpkgs.follows = "nixpkgs";

    osu-with-patches.url = "github:rszyma/osu/llm-perf-patches";
    osu-with-patches.flake = false;

    osu-framework-with-patches.url = "github:rszyma/osu-framework/llm-perf-patches";
    osu-framework-with-patches.flake = false;
  };

  outputs =
    inputs@{ self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: inputs.nixpkgs.lib.getName pkg == "osu-lazer";
      };
    in
    {
      packages.${system} = {
        default = self.packages.${system}.launcher;

        # Launcher for modified osu!lazer with performance patches.
        # No online functionality due to build from source.
        # Compiles pretty quickly - 1-2 minutes max.
        launcher = pkgs.callPackage ./nix/pkgs/osu-lazer-launcher/package.nix {
          inherit (self.packages.${system}) launch-wrapper;
          osu-lazer = self.packages.${system}.osu-lazer-source-patched;
        };

        # The launcher like the above, but additionally with a fix for 1-frame
        # microstutters (up to 16ms, depending on refresh rate), which happen specifically
        # when all of the following criteria are met:
        # - wayland compositor with direct scanout
        # - compositor which that leaves little time before each vblank (with a JIT rendering, e.g. Kwin, Mutter)
        # - AMD GPU + Mesa + EGL (openGL)
        # - a frame limiter well above the refresh rate (higher == worse)
        # It takes a while to compile: 5 to 20 minutes depending on CPU.
        launcher-with-amd-stutter-fix =
          pkgs.callPackage ./nix/pkgs/launcher-with-amd-stutter-fix/package.nix
            {
              inherit (self.packages.${system}) osu-lazer-launcher;
            };

        ####------------------####
        #### Components below ####
        ####------------------####

        # The launcher without a game: `launch-wrapper OSU [ARGS...]` runs any osu command.
        launch-wrapper = pkgs.callPackage ./nix/pkgs/launch-wrapper/package.nix {
          inherit (inputs.alsaforce.packages.${system}) alsaforce;
        };

        # osu and osu-framework built from the branches in the osu-with-patches and osu-framework-with-patches inputs.
        osu-lazer-source-patched = pkgs.callPackage ./nix/pkgs/osu-lazer-source-patched/package.nix {
          osuSrc = inputs.osu-with-patches;
          osuFrameworkSrc = inputs.osu-framework-with-patches;
        };
      };
    };
}
