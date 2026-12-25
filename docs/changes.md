# How osu-perf cuts lag and stutter

[osu-perf](../README.md) is a launcher and a set of patches for osu!lazer on Linux. This page lists each change, and how much it helps. [How to start it](getting-started.md)

Before you see a click on the screen, it goes through osu!, the graphics driver ([Mesa](https://www.mesa3d.org/)),
and the [compositor](https://en.wikipedia.org/wiki/Compositing_manager) (the program that draws the desktop, here [niri](https://github.com/niri-wm/niri)).
Before you hear it, it goes through the sound system.
Each of these can add delay or stutter, so we patch osu!, Mesa and niri, and bypass the sound system.
In each table, the largest effect comes first. The name of each change links to its code.

## Works with the official osu! (scores and pp count)

You can get most of the gains with the official osu!, with pp and scoreboards.

| Change | What it does | What you get | How to turn it on |
|---|---|---|---|
| [**Late compositing**](https://github.com/rszyma/niri/tree/max-render-time%2Badaptive) (patched niri) | draws the desktop just before each refresh, not a full refresh early. [Some other compositors](compositor.md#other-compositors) do this too | about 15 ms less input lag at 60 Hz, 4 ms at 180 Hz, than with niri without the patches | start the launcher in the [patched compositor](compositor.md) |
| [**Exclusive ALSA**](https://github.com/rszyma/alsaforce) | osu! plays directly on the sound card with a small buffer, without the sound server of the desktop ([PipeWire](https://pipewire.org/)) | hit sounds up to 20 ms sooner, about 14 ms with the [default buffer of the launcher](getting-started.md) | pick your sound card in the launcher. Other programs cannot use the card while you play |
| [**Stutter fix**](../nix/pkgs/mesa-with-fix/egl-wayland-trim-buffers-by-time.patch) (patched Mesa) | keeps spare frame buffers. Stock Mesa frees them all the time, and each new one can cost a frame | fewer dropped frames in fullscreen on AMD GPUs | "Patched Mesa" in the launcher |
| [**Direct scanout fix**](../nix/pkgs/mesa-with-fix/radeonsi-no-undisplayable-dcc-for-scanout.patch) (patched Mesa) | lets the display read the frames of osu! directly, without an extra copy by the compositor | less GPU work per frame, on some AMD integrated GPUs | "Patched Mesa" in the launcher |

## Needs the patched osu! (no scores, no pp)

You can try these patches in the [patched compositor](compositor.md). The launcher builds osu! from source with them, so there is no pp and no multiplayer while you play the patched osu!.

This is not meant to compete with the official osu!. It shows that there is still room for improvement, and the patches pinpoint the exact places.

| Change | What it does | What you get | On by default |
|---|---|---|---|
| [**Frame pacing**](https://github.com/rszyma/osu-framework/commit/3d29e2420) | draws one frame per refresh, timed to finish just before the compositor needs it | about the input lag of 1000 fps at only 180 fps, [or even 45](low-frame-rate.md), and an even cursor | yes |
| [**Fewer garbage collections**](https://github.com/rszyma/osu-framework/commit/b4074252f) (one of more than 10 patches) | makes less garbage in memory, and lets .NET collect it less often. Each [collection](https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/fundamentals) freezes the game for about 4.5 ms | a freeze about every 30 minutes, not every 15 seconds | yes |
| [**Short scheduler slice**](https://github.com/rszyma/osu-framework/commit/752ac0e38) | asks the [Linux scheduler](https://docs.kernel.org/scheduler/sched-eevdf.html) to run the threads of osu! sooner when other programs keep the CPU busy | up to 2 ms less delay under load | yes |
| [**Instant key presses**](https://github.com/rszyma/osu-framework/commit/e86963427) | a key or button press starts a game update at once, and does not wait for the next one | hits judged 0.5 ms sooner | yes |
| [**Instant hit sounds**](https://github.com/rszyma/osu-framework/commit/f488124dc) | the audio thread wakes up for each hit sound, not at a fixed interval | hit sounds 0.5 ms sooner | yes |
| [**Instant drawing**](https://github.com/rszyma/osu-framework/commit/c7ba4f945) | each game update is drawn at once. Only without frame pacing | 0.5 ms less input lag | yes |
| [**Late cursor**](https://github.com/rszyma/osu/commit/dbee1f5ea3) | reads the mouse again right before the cursor is drawn | the cursor is about 0.5 ms newer, less with Fresh input | no, "Late cursor" in the launcher |
| [**Event-driven input**](https://github.com/rszyma/osu-framework/commit/d52dc4e4a) | reads the mouse and the keyboard when something arrives, not once per millisecond | 0.45 ms less input lag | yes |
| [**Fresh input**](https://github.com/rszyma/osu-framework/commit/03a374180) | runs a game update right before each frame is drawn | the cursor is 0.4 ms newer | yes |
| [**Update rate above 1000 Hz**](https://github.com/rszyma/osu-framework/commit/8d8c000f0) | raises the limit of osu! for game updates | the cursor is about 0.25 ms newer at 2000 Hz, less with Fresh input | no |
| [**Merged mouse movements**](https://github.com/rszyma/osu-framework/commit/7d8016040) | handles all mouse reports of one update together | 0.1 ms less CPU work per update with a 4000 Hz mouse | yes |
| [**Mouse before keys**](https://github.com/rszyma/osu-framework/commit/6aa8cf759) | moves the cursor first, and then handles the key press | a tap counts where the cursor is now, not where it was one update ago. This is closer to osu!stable | yes |
| [**Current song time**](https://github.com/rszyma/osu/commit/5f9087cdca) | moves the song time forward first, and then judges the key press | a tap is no longer judged up to 1 ms too early. This is closer to osu!stable | yes |

Frame pacing needs Wayland and the OpenGL renderer, which is the default of osu! on Linux. [Why not Vulkan?](low-frame-rate.md#why-opengl-and-not-vulkan)
It is most exact with the patched compositor (niri). In other compositors, osu! has to learn from late frames when a frame has to be ready.

Most numbers are estimates from the code, compared with the official osu! at 1000 updates per second.
Only the 4 ms of niri at 180 Hz are measured.
The osu! wiki explains [why latency and frame rate are linked](https://github.com/ppy/osu/wiki/Latency-and-unlimited-frame-rates).
Do not add the numbers up: some apply only to the screen, and others only to hits or sound.

## The four configurations, part by part

The launcher can start the official or the patched osu!, on your desktop or in the [patched compositor](compositor.md).
This is what each part costs:

| | Official osu! | Official osu! + patched compositor | Patched osu! | Patched osu! + patched compositor |
|---|---|---|---|---|
| Input lag that the compositor adds at 60 Hz | 17 ms | 2 ms | 17 ms | 2 ms |
| Input lag that the compositor adds at 180 Hz | 6 ms | 2 ms | 6 ms | 2 ms |
| Key press waits for the next update | 0.5 ms | 0.5 ms | no | no |
| Hit sound waits for the audio thread | 0.5 ms | 0.5 ms | no | no |
| Garbage collection freeze (4.5 ms) | every 15 s | every 15 s | every 30 min | every 30 min |
| [Live view of late frames](stutter.md) | ✖ | ✔, less detail | ✖ | ✔ |

The 17 ms and 6 ms are for a compositor that draws right after each refresh, such as niri without our patches.
[GNOME and KDE draw later](compositor.md#other-compositors), so they add less.

## Will these patches get into osu! and niri?

Not as they are. They were written with an LLM, and neither [osu!](https://github.com/ppy/osu/blob/master/CONTRIBUTING.md) nor [niri](https://github.com/niri-wm/niri/blob/main/CONTRIBUTING.md) accepts that.
But they show what helps and by how much, so somebody could write them again by hand.

### osu!

Most of the patches do not depend on frame pacing, and could go in one by one.
We do not expect that osu! accepts frame pacing like ours, as it works only on Linux with Wayland.
Frame pacing for all platforms needs these steps first:

1. Wayland gets a standard protocol with which a compositor tells its deadline.
   There is a [proposal to add the deadline to the presentation-time protocol](https://gitlab.freedesktop.org/wayland/wayland-protocols/-/merge_requests/454).
2. SDL, the library which osu! uses for windows and input, supports it, together with the equivalents on other platforms.
   SDL has open requests for [presentation protocols](https://github.com/libsdl-org/SDL/issues/9559)
   and for [frame pacing](https://github.com/libsdl-org/SDL/issues/10160).
3. osu! updates SDL, and gets frame pacing that works on all platforms.

### niri

The patches trade safety for latency: the later niri draws, the easier a frame comes too late. For a game, that can be worth it. For a desktop, it matters less.
The maintainer of niri gave [this and other reasons](https://github.com/niri-wm/niri/pull/4692#issuecomment-6185261317) to wait with the same idea, in a pull request of somebody else.

## The code of all patches

- [osu! with the patches](https://github.com/rszyma/osu/tree/perf-patches)
- [osu-framework with the patches](https://github.com/rszyma/osu-framework/tree/perf-patches), which has most of the changes: input, sound, memory and frame pacing
- [niri with the patches](https://github.com/rszyma/niri/tree/max-render-time%2Badaptive), which composites late and reports its deadline
