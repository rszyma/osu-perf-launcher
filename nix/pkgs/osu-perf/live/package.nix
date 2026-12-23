# The live panel of `osu-perf doctor --live`.
{ lib, rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "osu-perf-live";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
      ./examples
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;
  meta.mainProgram = "osu-perf-live";
}
