{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    alsaforce = {
      url = "github:rszyma/alsaforce";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Sources of osu-lazer-source-patched. These are only fetched when that package is built.
    # Run `nix flake update osu-src osu-framework-src` to build newer commits of the branches,
    # or use --override-input to build local clones or other branches.
    osu-src = {
      url = "github:rszyma/osu/llm-perf-patches";
      flake = false;
    };
    osu-framework-src = {
      url = "github:rszyma/osu-framework/llm-perf-patches";
      flake = false;
    };
  };

  outputs =
    inputs@{ self, ... }:
    let
      system = "x86_64-linux";
      # osu-lazer is unfree: it bundles libbass, and osu's resources are CC BY-NC.
      pkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate =
          pkg:
          builtins.elem (inputs.nixpkgs.lib.getName pkg) [
            "osu-lazer-bin"
            "osu-lazer"
          ];
      };
      inherit (inputs.alsaforce.packages.${system}) alsaforce;
    in
    {
      packages.${system} = {
        default = self.packages.${system}.osu-lazer-launcher;
        osu-lazer-launcher = pkgs.callPackage ./nix/pkgs/osu-lazer-launcher/package.nix {
          inherit alsaforce;
          osu-lazer = self.packages.${system}.osu-lazer-bin;
        };
        osu-lazer-bin = pkgs.callPackage ./nix/pkgs/osu-lazer-bin/default.nix { };

        # osu and osu-framework built from the branches in the osu-src and osu-framework-src inputs.
        osu-lazer-source-patched = pkgs.callPackage ./nix/pkgs/osu-lazer-source-patched/package.nix {
          osuSrc = inputs.osu-src;
          osuFrameworkSrc = inputs.osu-framework-src;
        };
        osu-lazer-launcher-source = pkgs.callPackage ./nix/pkgs/osu-lazer-launcher/package.nix {
          inherit alsaforce;
          osu-lazer = self.packages.${system}.osu-lazer-source-patched;
          updateRatePicker = true;
        };
      };
    };
}
