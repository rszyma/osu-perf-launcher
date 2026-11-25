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
  osu-lazer,
}:
writeShellApplication {
  name = "osu-lazer-launcher";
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
    OSU_GAME=${lib.getExe osu-lazer}
  ''
  + builtins.readFile ./osu-lazer-launcher.sh;
}
