# The launcher together with the patched niri, to run from a text console without a desktop.
{
  lib,
  writeShellApplication,
  brightnessctl,
  coreutils,
  foot,
  glibc,
  gnugrep,
  gnused,
  jq,
  wireplumber, # wpctl
  stdenv,
  xwayland-satellite, # osu! on X11
  niri,
  osu-perf,
}:
let
  session = writeShellApplication {
    name = "osu-perf-session";
    runtimeInputs = [
      foot
      gnugrep
      jq
      niri
    ];
    text = ''
      OSU_PERF=${lib.getExe osu-perf}
    ''
    + builtins.readFile ./session.sh;
  };
in
writeShellApplication {
  name = "osu-perf-with-compositor";
  runtimeInputs = [
    brightnessctl
    coreutils
    foot
    gnugrep
    gnused
    niri
    osu-perf # for `osu-perf doctor` in another terminal
    wireplumber
    xwayland-satellite
  ];
  text = ''
    GLIBC=${glibc.version}
    GCC=${stdenv.cc.cc.version}
    NIRI_KDL=${./niri.kdl}
    SESSION=${lib.getExe session}
  ''
  + builtins.readFile ./compositor.sh;
}
