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
  stdenv,
  alsa-utils, # aplay, alsactl
  coreutils, # realpath, mktemp, chmod --reference, sort
  gawk,
  gitMinimal, # branches of local clones
  gnugrep,
  gnused,
  gum,
  gzip, # zcat
  jq,
  pipewire, # pw-dump
  psmisc, # fuser
  wayland-utils, # wayland-info
  wireplumber, # wpctl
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

  doctor = writeShellApplication {
    name = "osu-perf-doctor";
    runtimeInputs = [
      coreutils
      gawk
      gnugrep
      gnused
      gzip
    ];
    text = ''
      # Shows only the frames of the patched osu, which is built for x86_64.
      HAS_LIVE=${lib.optionalString stdenv.hostPlatform.isx86_64 "1"}
      SELF_FLAKE=${lib.escapeShellArg flake}
      WATCH_BT=${./watch.bt}
      WATCH_AMDGPU_BT=${./watch-amdgpu.bt}
      WATCH_SOUND_BT=${./watch-sound.bt}
    ''
    + builtins.readFile ./doctor.sh;
  };

  # nix comes from the system: it needs the system's config and daemon.
  launcher = writeShellApplication {
    name = "osu-perf";
    runtimeInputs = [
      alsa-utils
      coreutils
      gitMinimal
      gum
      jq
      pipewire
      psmisc
      wayland-utils
      wireplumber
    ];
    text = ''
      ALSAFORCE=${lib.getExe alsaforce}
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
