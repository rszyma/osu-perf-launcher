# The live panel of `osu-perf doctor --live`.
{ lib, rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "osu-perf-live";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../live;
    fileset = lib.fileset.unions [
      ../live/Cargo.toml
      ../live/Cargo.lock
      ../live/src
      ../live/examples
    ];
  };
  cargoLock.lockFile = ../live/Cargo.lock;
  meta.mainProgram = "osu-perf-live";
}
