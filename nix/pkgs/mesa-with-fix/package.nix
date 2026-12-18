# Mesa with a fix for 1-frame microstutters (up to 16 ms, depending on refresh rate), which happen
# when all of these are true:
# - a Wayland compositor with direct scanout
# - a compositor which leaves little time before each vblank (JIT rendering, e.g. Mutter's
#   "dynamic max render time", KWin's latency setting)
# - AMD GPU + Mesa + EGL (OpenGL)
# - a frame limiter well above the refresh rate (higher is worse)
#
# Wayland EGL frees a spare buffer 20 swaps after its last use, which at osu's frame rates is a
# few tens of ms. Every new buffer costs a copy on its first direct scanout on amdgpu, which can
# make the compositor miss a vblank.
#
# osu-perf points osu's EGL at it with __EGL_VENDOR_LIBRARY_FILENAMES.
{ mesa }:
mesa.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./egl-wayland-trim-buffers-by-time.patch ];
})
