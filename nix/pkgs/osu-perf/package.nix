# osu-perf: picks how to build osu and its latency settings on one screen, builds it with the
# system's nix, and runs it. `osu-perf doctor` checks the system and a running osu instead,
# `osu-perf doctor --live` shows the way of each frame to the screen, and
# `osu-perf doctor --watch` traces page flips during play.
{
  lib,
  callPackage,
  writeShellApplication,
  makeDesktopItem,
  symlinkJoin,
  coreutils, # realpath, mktemp, chmod --reference, sort
  gitMinimal, # branches of local clones
  gum,
  gzip,
  jq,
  psmisc, # fuser
  python3Minimal,
  wayland-utils, # wayland-info
  xdg-terminal-exec,
  alsaforce,
  # The flake that builds osu, and has the bpftrace and the live view for the doctor. By default
  # the one this package comes from.
  flake,
  # The glibc and the gcc that this flake builds osu with, if they are known.
  lockedVersions ? null,
}:
let
  live = callPackage ./live/package.nix { };
  card = callPackage ./card/package.nix { };

  # Starts doctor.py, which finds the bpftrace scripts next to it.
  doctor = writeShellApplication {
    name = "osu-perf-doctor";
    runtimeInputs = [ gzip ]; # for /proc/config.gz
    text = ''
      export OSU_PERF_DOCTOR="$0"
      export OSU_PERF_FLAKE=${lib.escapeShellArg flake}
      exec ${lib.getExe python3Minimal} -I ${
        lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions [
            ./doctor.py
            ./watch.bt
            ./watch-amdgpu.bt
            ./watch-sound.bt
          ];
        }
      }/doctor.py "$@"
    '';
  };

  # nix comes from the system: it needs the system's config and daemon.
  launcher = writeShellApplication {
    name = "osu-perf";
    runtimeInputs = [
      coreutils
      gitMinimal
      gum
      jq
      psmisc
      wayland-utils
    ];
    text = ''
      ALSAFORCE=${lib.getExe alsaforce}
      CARD_TOOL=${lib.getExe card}
      DOCTOR=${lib.getExe doctor}
      SELF_FLAKE=${lib.escapeShellArg flake}
      LOCKED_GLIBC=${lib.escapeShellArg (lockedVersions.glibc or "")}
      LOCKED_GCC=${lib.escapeShellArg (lockedVersions.gcc or "")}
    ''
    + builtins.readFile ./launcher.sh;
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
