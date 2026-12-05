{
  lib,
  writeShellApplication,
  launch-wrapper,
  osu-lazer,
}:
writeShellApplication {
  name = "osu-lazer-launcher";
  text = ''
    exec ${lib.getExe launch-wrapper} ${lib.getExe osu-lazer} "$@"
  '';
}
