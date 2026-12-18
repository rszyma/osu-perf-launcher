# osu-perf: picks how to build osu and its latency settings on one screen, builds it with the
# system's nix, and runs it. `osu-perf doctor` checks the system and a running osu instead.
{
  lib,
  writeShellApplication,
  alsa-utils, # aplay
  coreutils, # realpath, mktemp, chmod --reference, sort
  gawk,
  git, # branches of local clones
  gnugrep,
  gnused,
  gum,
  gzip, # zcat
  jq,
  pipewire, # pw-dump
  psmisc, # fuser
  wireplumber, # wpctl
  alsaforce,
  # The flake that builds osu, by default the one this package comes from.
  flake,
  # The flake's latest version, for the "GitHub" choice of the recipes.
  upstreamFlake ? "github:rszyma/osu-perf-launcher",
}:
let
  doctor = writeShellApplication {
    name = "osu-perf-doctor";
    runtimeInputs = [
      coreutils
      gawk
      gnugrep
      gnused
      gzip
      pipewire
    ];
    text = builtins.readFile ./doctor.sh;
  };
in
# nix comes from the system: it needs the system's config and daemon.
writeShellApplication {
  name = "osu-perf";
  runtimeInputs = [
    alsa-utils
    coreutils
    git
    gum
    jq
    pipewire
    psmisc
    wireplumber
  ];
  text = ''
    ALSAFORCE=${lib.getExe alsaforce}
    DOCTOR=${lib.getExe doctor}
    SELF_FLAKE=${lib.escapeShellArg flake}
    UPSTREAM_FLAKE=${lib.escapeShellArg upstreamFlake}
  ''
  + builtins.readFile ./launcher.sh;
  passthru = { inherit doctor; };
  meta.mainProgram = "osu-perf";
}
