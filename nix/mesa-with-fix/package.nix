# Mesa with two fixes for apps on Wayland compositors with direct scanout, each of which can be
# left out to compare.
#
# 1. trimFix: 1-frame microstutters (up to 16 ms, depending on refresh rate), which happen when all of
#    these are true:
#    - a Wayland compositor with direct scanout
#    - a compositor which leaves little time before each vblank (JIT rendering, e.g. Mutter's
#      "dynamic max render time", KWin's latency setting)
#    - AMD GPU + Mesa + EGL (OpenGL)
#    - a frame limiter well above the refresh rate (higher is worse)
#
#    Wayland EGL frees a spare buffer 20 swaps after its last use, which at osu's frame rates is a
#    few tens of ms. Every new buffer costs a copy on its first direct scanout on amdgpu, which can
#    make the compositor miss a vblank.
#
# 2. scanoutFix: no direct scanout at all of EGL apps on AMD GPUs without displayable DCC (e.g. the
#    Raphael and Mendocino iGPUs), with a compositor on linux-dmabuf v6 (e.g. niri). Two patches:
#    - Wayland EGL ignores the per-surface feedback of v6, which has no main_device event, so it
#      never allocates for scanout. Backport of
#      https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/47375 (not merged yet).
#    - radeonsi then picks a DCC modifier from the compositor's scanout tranche, but marks every
#      DCC surface as not displayable on these GPUs, so the compositor's import for scanout fails
#      and it composites each frame. The same class of bug in RADV (DCC that cannot be scanned
#      out, from the scanout tranche): https://gitlab.freedesktop.org/mesa/mesa/-/issues/17231
#
# osu-perf points osu's EGL at it with __EGL_VENDOR_LIBRARY_FILENAMES.
{
  lib,
  mesa,
  trimFix ? true,
  scanoutFix ? true,
}:
mesa.overrideAttrs (old: {
  patches =
    (old.patches or [ ])
    ++ lib.optional trimFix ./egl-wayland-trim-buffers-by-time.patch
    ++ lib.optionals scanoutFix [
      ./egl-wayland-surface-feedback-dmabuf-v6.patch
      ./radeonsi-no-undisplayable-dcc-for-scanout.patch
    ];
})
