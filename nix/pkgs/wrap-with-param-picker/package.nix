{
  lib,
  writeShellApplication,
  alsa-utils, # aplay
  coreutils, # realpath, mktemp, chmod --reference, sort
  fzf,
  jq,
  pipewire, # pw-dump
  psmisc, # fuser
  wireplumber, # wpctl
  alsaforce,
  pkg,
  name ? pkg.name,
}:
writeShellApplication {
  name = "${name}-with-param-picker";
  runtimeInputs = [
    alsa-utils
    coreutils
    fzf
    jq
    pipewire
    psmisc
    wireplumber
  ];
  text = ''
    set -- ${lib.escapeShellArg (lib.getExe pkg)} "$@"
    ALSAFORCE=${lib.getExe alsaforce}
  ''
  + builtins.readFile ./launch-wrapper.sh;
}
