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
  osu-lazer-bin-patched,
  # Whether the game reads OSU_FRAMEWORK_MAXIMUM_FPS, so that the launcher offers a menu for it.
  updateRatePicker ? false,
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
    OSU_GAME=${lib.getExe osu-lazer-bin-patched}
    UPDATE_RATE_PICKER=${lib.optionalString updateRatePicker "1"}
  ''
  + builtins.readFile ./osu-lazer-launcher.sh;
}
