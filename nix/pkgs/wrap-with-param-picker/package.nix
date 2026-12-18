{
  lib,
  writeShellApplication,
  alsa-utils, # aplay
  coreutils, # realpath, mktemp, chmod --reference, sort
  gawk,
  gnugrep,
  gnused,
  gum,
  gzip, # zcat
  jq,
  pipewire, # pw-dump
  psmisc, # fuser
  wireplumber, # wpctl
  alsaforce,
  pkg,
  name ? pkg.name,
}:
let
  # Checks the system and a running osu for settings which affect latency.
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
writeShellApplication {
  name = "${name}-with-param-picker";
  runtimeInputs = [
    alsa-utils
    coreutils
    gum
    jq
    pipewire
    psmisc
    wireplumber
  ];
  text = ''
    set -- ${lib.escapeShellArg (lib.getExe pkg)} "$@"
    ALSAFORCE=${lib.getExe alsaforce}
    DOCTOR=${lib.getExe doctor}
  ''
  + builtins.readFile ./launch-wrapper.sh;
  passthru = { inherit doctor; };
}
