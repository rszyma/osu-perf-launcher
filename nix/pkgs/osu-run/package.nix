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
}:
writeShellApplication {
  name = "osu-run";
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
    ALSAFORCE=${lib.getExe alsaforce}
  ''
  + builtins.readFile ./osu-run.sh;
}
