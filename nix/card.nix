# Takes the sound card from the sound server while osu runs. In C, as the Rust compiler is a big
# download for everyone who starts the launcher.
{
  stdenv,
  alsa-lib,
  dbus,
  pkg-config,
}:
stdenv.mkDerivation {
  pname = "osu-perf-card";
  version = "0.1.0";
  src = ../card/card.c;
  dontUnpack = true;
  strictDeps = true;
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    alsa-lib
    dbus
  ];
  buildPhase = ''
    $CC -O2 -Wall -Wextra -Werror $src -o osu-perf-card $(pkg-config --cflags --libs alsa dbus-1)
  '';
  installPhase = ''
    install -Dm755 osu-perf-card $out/bin/osu-perf-card
  '';
  meta.mainProgram = "osu-perf-card";
}
