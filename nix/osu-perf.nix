# osu-perf: picks how to build osu and its latency settings on one screen, builds it with the
# system's nix, and runs it. `osu-perf doctor` checks the system and a running osu instead,
# `osu-perf doctor --live` shows the way of each frame to the screen, and
# `osu-perf doctor --watch` traces page flips during play.
{
  lib,
  callPackage,
  runCommand,
  writeShellApplication,
  makeDesktopItem,
  symlinkJoin,
  gum,
  gzip,
  python3Minimal,
  xdg-terminal-exec,
  alsaforce,
  # The flake that builds osu, and has the bpftrace and the live view for the doctor. By default
  # the one this package comes from.
  flake,
  # The glibc and the gcc that this flake builds osu with, if they are known.
  lockedVersions ? null,
}:
let
  live = callPackage ./live.nix { };
  card = callPackage ./card.nix { };

  # Starts doctor.py, which finds the bpftrace scripts next to it.
  doctor = writeShellApplication {
    name = "osu-perf-doctor";
    runtimeInputs = [ gzip ]; # for /proc/config.gz
    text = ''
      export OSU_PERF_DOCTOR="$0"
      export OSU_PERF_FLAKE=${lib.escapeShellArg flake}
      exec ${lib.getExe python3Minimal} -I ${
        lib.fileset.toSource {
          root = ../doctor;
          fileset = lib.fileset.unions [
            ../doctor/doctor.py
            ../doctor/watch.bt
            ../doctor/watch-amdgpu.bt
            ../doctor/watch-sound.bt
          ];
        }
      }/doctor.py "$@"
    '';
  };

  # Compiled, as Python cannot keep the compiled files in the store, and the launcher starts slower
  # without them.
  launcherCode = runCommand "osu-perf-launcher" { nativeBuildInputs = [ python3Minimal ]; } ''
    mkdir $out
    cp ${../launcher}/*.py $out
    python3 -m compileall -q --invalidation-mode unchecked-hash $out
  '';

  # nix comes from the system: it needs the system's config and daemon. So does git, which only local
  # clones need.
  launcher = writeShellApplication {
    name = "osu-perf";
    runtimeInputs = [ gum ];
    text = ''
      export ALSAFORCE=${lib.getExe alsaforce}
      export BASH_PROGRAM="$BASH"
      export CARD_TOOL=${lib.getExe card}
      export DOCTOR=${lib.getExe doctor}
      export SELF_FLAKE=${lib.escapeShellArg flake}
      export LOCKED_GLIBC=${lib.escapeShellArg (lockedVersions.glibc or "")}
      export LOCKED_GCC=${lib.escapeShellArg (lockedVersions.gcc or "")}
      exec ${lib.getExe python3Minimal} -I ${launcherCode} "$@"
    '';
  };

  # Opens the launcher in the default terminal (xdg-terminal-exec), not in the one which the
  # app launcher picks for Terminal=true.
  desktopItem = makeDesktopItem {
    name = "osu-perf";
    desktopName = "Osu Perf Launcher";
    comment = "Build and start osu! with latency settings";
    exec = "${lib.getExe xdg-terminal-exec} ${lib.getExe launcher} --hold";
    icon = "applications-games";
    categories = [ "Game" ];
  };
in
symlinkJoin {
  name = "osu-perf";
  paths = [
    launcher
    desktopItem
  ];
  passthru = {
    inherit
      card
      doctor
      launcher
      live
      ;
  };
  meta.mainProgram = "osu-perf";
}
