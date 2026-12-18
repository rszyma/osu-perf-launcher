{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nixpkgs-mesa-pin.url = "github:NixOS/nixpkgs/0239e8531fa85b5e6c75eb4bac462c20a9aae230"; # (2026-12-01) Pin mesa so it doesn't get rebuilt that often.
    # The Mesa fix "on, system nixpkgs": osu-perf overrides it with the system's nixpkgs, so that Mesa
    # matches the system's.
    nixpkgs-mesa-system.follows = "nixpkgs";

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
    inputs@{ self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: inputs.nixpkgs.lib.getName pkg == "osu-lazer";
      };
      mesaWithFix = mesa: pkgs.callPackage ./nix/pkgs/mesa-with-fix/package.nix { inherit mesa; };
    in
    {
      packages.${system} = {
        default = self.packages.${system}.osu-perf;

        # The launcher: picks how to build osu and its latency settings on one screen, then
        # builds osu from the parts below (with the system's nix) and runs it.
        # `osu-perf doctor` checks the system and a running osu instead.
        osu-perf = pkgs.callPackage ./nix/pkgs/osu-perf/package.nix {
          inherit (inputs.alsaforce.packages.${system}) alsaforce;
          flake = "path:${self}";
        };
        doctor = self.packages.${system}.osu-perf.doctor;

        # osu!lazer built from the osu and osu-framework branches with the latency patches.
        # No online functionality due to build from source. Compiles in 1-2 minutes.
        osu-source = pkgs.callPackage ./nix/pkgs/osu-lazer-source-patched/package.nix {
          osuSrc = inputs.osu-with-patches;
          osuFrameworkSrc = inputs.osu-framework-with-patches;
        };
        # The stock release, for comparison.
        osu-release = inputs.lazer-tracking.packages.${system}.lazer;

        # Mesa with the fix for buffer churn stutters (see the package), from the pinned
        # nixpkgs (rebuilds rarely) or from the system's nixpkgs (matches its Mesa).
        # Each takes 5 to 20 minutes to compile.
        mesa-fix-pinned = mesaWithFix inputs.nixpkgs-mesa-pin.legacyPackages.${system}.mesa;
        mesa-fix-system = mesaWithFix inputs.nixpkgs-mesa-system.legacyPackages.${system}.mesa;
      };
    };
}
