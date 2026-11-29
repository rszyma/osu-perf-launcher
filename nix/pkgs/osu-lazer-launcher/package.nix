{
  lib,
  writeShellApplication,
  osu-run,
  osu-lazer,
}:
writeShellApplication {
  name = "osu-lazer-launcher";
  text = ''
    exec ${lib.getExe osu-run} ${lib.getExe osu-lazer} "$@"
  '';
}
