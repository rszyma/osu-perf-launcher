{
  lib,
  writeShellApplication,
  mesa,
  osu-lazer-launcher,
}:
let
  # Wayland EGL frees a spare buffer 20 swaps after its last use, which at osu's frame rates is a
  # few tens of ms. Every new buffer costs a copy on its first direct scanout on amdgpu, which can
  # make the compositor miss a vblank.
  mesa-with-fix = mesa.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./egl-wayland-trim-buffers-by-time.patch ];
  });
in
writeShellApplication {
  name = "launcher-with-amd-stutter-fix";
  text = ''
    export __EGL_VENDOR_LIBRARY_FILENAMES=${mesa-with-fix}/share/glvnd/egl_vendor.d/50_mesa.json
    exec ${lib.getExe osu-lazer-launcher} "$@"
  '';
}
