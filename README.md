# osu-perf

A launcher for osu!lazer on Linux, with tools that find the cause of stutter and delay.
It can also build osu! with experimental latency patches.

```console
nix run github:rszyma/osu-perf-launcher
```

For the lowest latency, run it from a text console, [with its own compositor](#run-it-with-its-own-compositor):

```console
nix run github:rszyma/osu-perf-launcher#tty
```

![The menu of the launcher, with the settings and Launch](images/launcher.png)

This project is not affiliated with osu! or ppy.

## Goals

1. **Help people diagnose their osu! problems**, such as stutter, input delay, late hit sounds, and crackles.
   The doctor checks the settings of the system.
   The live view shows each late frame and its probable cause while you play.
2. **Show how low the latency of osu! can be**, and that low latency does not need a high frame rate.
   We hope that these improvements go upstream one day.

This project does not want to compete with the official osu!.
The patched build is an experiment, and it does not submit scores.
The launcher can also run the official release or your installed osu!.

## Smooth and fast at a low frame rate

Usually, low latency needs very many frames per second, most of which nobody sees.
Frame pacing does this in a different way:

- osu! draws one frame for each refresh of the display, as late as is safe.
- The compositor also waits, and shows the frame just before the refresh.
- The compositor tells osu! its deadline, so osu! does not have to guess.

So the game can be smooth and have low latency at a low frame rate and on a display with a low refresh rate.
This experiment shows that it is possible, and you can try it today.

This does not need a gaming PC or a fast display.
The numbers below come from a real 12-minute session on a laptop from 2021 for home and office use, not for games:
an HP 15s-eq1xxx with a Ryzen 5 4500U and its integrated graphics.
The display ran at only 45 Hz and osu! at only 45 frames per second,
with the patched osu! and a patched niri, on AC power (2026-12-24):

| | |
|---|---|
| Display | 45 Hz, one refresh is 22.2 ms |
| Frame rate | 45 frames per second |
| Typical time from the game update to the screen | 5.3 ms |
| Repeated frames | 26 in 33,002 refreshes |

So the typical delay is about a quarter of one refresh.

This time does not include the keyboard, the mouse, and the response time of the display.

### A big win for laptops

Fewer frames are less work, so the computer stays cooler and uses less power.
This matters most on a laptop: when it gets too hot, it clocks down, and that causes stutter.

With 0.84 ms of GPU time per frame, as in the session above:

| Frames per second | The GPU is busy |
|---|---|
| 45, with frame pacing | about 4 % of the time |
| 1000, for low latency without frame pacing | about 84 % of the time |

This is a calculation from the time per frame. We did not measure the power and the heat yet.

## An integrated GPU is enough, and recommended

osu! can run with low latency on the integrated GPU of the CPU.
All results here come from integrated GPUs.

In the example above, the GPU typically needed 0.84 ms to draw a frame, and at most 1.08 ms for 99 % of the frames.
So with frame pacing, even an infinitely fast graphics card would save less than a millisecond on a typical frame.
A dedicated graphics card makes sense for osu! only if you want very many frames per second, and frame pacing removes the need for them.

If your computer has both, we recommend to run osu! on the integrated GPU, with the display connected to it:

- A dedicated graphics card uses more power, for almost no gain.
- If osu! runs on one GPU and the display is connected to the other, each frame has to be copied between them.
  In our test, this made the compositor start each frame more than 1 ms earlier, which adds as much latency.

The numbers of that test, on the desktop at 180 Hz with the display on the integrated GPU:

| osu! runs on | Work of the compositor per frame | It starts before the refresh by |
|---|---|---|
| the NVIDIA card (each frame is copied and composited) | about 1.65 ms | 2.6 to 3 ms |
| the integrated GPU (shown directly) | 0.03 to 0.2 ms | 1.15 to 1.3 ms |

## The main caveat: stutter

Frame pacing depends more on a well configured system than a very high frame rate does.
Each frame starts as late as is safe, so it has little spare time, and there is no other new frame to show in its place.
If something holds osu! up for a millisecond or two, the frame can miss its refresh, and you can see a stutter.
The pacer starts earlier after late frames, but it cannot repair a badly configured system.

### Why stutters happen

Usually, the hardware is not the reason.
In our experience, most stutters come from software: a bug, or a default that does not fit games.
So most of them can be fixed in software, and often there is already a setting for it, only not turned on by default.

Examples that we found during this project:

| Where | What went wrong | Fix |
|---|---|---|
| osu! | garbage collections paused all threads for about 4.5 ms | a setting of .NET, which our build uses |
| Graphics driver (Mesa) | it freed spare buffers too soon, and each new one could cost a frame | a patch, in this project |
| GPU driver | the GPU clocks down between frames, so each frame takes longer | a setting: the power level |
| Compositor | it started too early, which adds latency, or too late, which drops frames | a patch and a setting in niri |
| Linux, CPU clocks | the CPU clocks up slowly for short bursts of work | a setting: the CPU governor |
| Linux scheduler | on a busy CPU, osu! waits for other programs | a shorter time slice, which our build asks for |
| Linux, clock (TSC) | on 12 of 16 boots of our laptop, the kernel measured the fast clock of the CPU wrongly and used a slow one, so each look at the time took about a microsecond | kernel parameters, which depend on the computer |
| gamemode | it can limit osu! to a few CPU cores | a setting: `pin_cores=no` |

Some limits are real: a computer that is too hot, or one that is too slow for the game.
A low frame rate helps with both.

### How to find the reason

This is why the doctor is a part of this project.
It has more than 20 checks, and suggests a fix for most problems that it finds:

| Where | Checks | Examples |
|---|---|---|
| System | 16 | CPU and GPU clocks, power, heat, timers, kernel preemption, gamemode, USB hubs |
| Running osu! | 4 | thread priorities, CPU cores, audio buffer, environment variables |
| Measured while you play | 4 | direct scanout, timing of niri, sound that cuts out, silence at the start of hit sounds |

During play, the live view records each late frame, says which part was slow, such as the CPU, the GPU, or the compositor,
and suggests what is wrong.
It cannot explain every stutter: some stay "unknown", and then the kernel traces below can help.

## Tested hardware

So far, the frame pacing was tested on two computers.
Both run NixOS with its stock Linux 7.3 kernel, so no patched or real-time kernel is necessary, and a patched niri:

| | Laptop | Desktop |
|---|---|---|
| Model | HP Laptop 15s-eq1xxx, from 2021 | custom built |
| CPU | AMD Ryzen 5 4500U (6 cores) | AMD Ryzen 9 9950X |
| GPU | AMD Radeon Vega, integrated in the CPU | AMD Radeon, integrated in the CPU |
| Display | the internal one, 1920x1080 at 45 Hz (a custom mode) | an external one on HDMI, 1920x1080 at 180 Hz and 60 Hz |

Intel GPUs, and displays connected to an NVIDIA card, are not tested yet.
Results from other hardware are welcome.

## Will the official osu! get frame pacing?

Small fixes from the patches can go upstream on their own.
We do not expect that osu! accepts the frame pacer from this project: it works only on Linux with Wayland.
A solution for all platforms needs these steps first:

1. Wayland gets a standard protocol with which a compositor tells its deadline.
   There is a [proposal to add the deadline to the presentation-time protocol](https://gitlab.freedesktop.org/wayland/wayland-protocols/-/merge_requests/454).
2. SDL, the library which osu! uses for windows and input, supports it, together with the equivalents on other platforms.
   SDL has open requests for [presentation protocols](https://github.com/libsdl-org/SDL/issues/9559)
   and for [frame pacing](https://github.com/libsdl-org/SDL/issues/10160).
3. osu! updates SDL, and gets frame pacing that works on all platforms.

Until then, this project is a way to try the result and to measure it.

The code of the experiment:

- [osu! with the patches](https://github.com/rszyma/osu/tree/llm-perf-patches)
- [osu-framework with the patches](https://github.com/rszyma/osu-framework/tree/llm-perf-patches), which has the frame pacer
- [niri with the patches](https://github.com/rszyma/niri/tree/max-render-time%2Badaptive), which composites late and reports its deadline

## Requirements

Frame pacing needs Wayland.
It works best with a compositor that reports its deadline, which so far is only a patched niri.
With other compositors, osu! finds the deadline from late frames.
To try the patched niri without a change to your desktop, use the command in the next section.

## Run it with its own compositor

This starts the patched niri with the launcher in it, so you can try the frame pacing without a change to your desktop:

1. Press Ctrl+Alt+F2 and log in. A console with kmscon works too.
2. Run the command:

   ```console
   nix run github:rszyma/osu-perf-launcher#tty
   ```

Until you pick another osu!, the menu starts on the patched one, which has the frame pacing.
It can log in, but it does not submit scores.
niri stops when you close the launcher.
Ctrl+Alt+F1 usually goes back to your desktop, on some systems another F key.
The first start takes some minutes, because it compiles niri.

It needs the graphics driver in `/run/opengl-driver`.
NixOS has it there.
On other distributions, [Home Manager](https://github.com/nix-community/home-manager/blob/master/docs/manual/usage/gpu-non-nixos.md) sets it up with `targets.genericLinux.gpu.enable = true`, but we did not test that yet.

The built-in config turns mouse acceleration, animations and gaps off, and uses the highest refresh rate of each monitor.
With several monitors, the menu and osu! open on the fastest one, and the others stay on.
To change something, write [niri settings](https://github.com/niri-wm/niri/wiki/Configuration:-Introduction) into `~/.config/osu-perf/niri.kdl`:

```kdl
output "DP-1" {
    mode "1920x1080@144"
}
```

If that file has an `output`, the launcher does not change the refresh rate of any monitor.
To pick the monitor yourself, put `focus-at-startup` into its `output`.

| Keys | Do |
|---|---|
| Super+Enter | open a terminal, for example for `doctor --live` |
| Alt+Tab | go to another window |
| Super+Shift+E | quit niri |
| Super+Shift+/ | show all keys |

The menu shows these keys too.

## Settings

The menu explains each setting. These are the ones for frames and input:

![The settings for frames and input, each with a short explanation](images/settings.png)

And these for sound:

![The settings for sound, with the sound card, the volume and the buffer](images/sound.png)

## Find a problem

| Command | Does |
|---|---|
| `osu-perf doctor` | checks the settings of the system and a running osu! |
| `osu-perf doctor --live` | shows the latency, the late frames, and their causes while you play |
| `osu-perf doctor --watch-sound` | traces the sound card to find why the sound cut out (needs root) |

Without an installation, put the arguments after `--`:

```console
nix run github:rszyma/osu-perf-launcher -- doctor
```

![The doctor, with its checks of the system and of osu!](images/doctor.png)

`Launch with live view` in the menu starts osu! together with the live view.
It keeps a recording of the last session, which you can open again or send to somebody who helps you.
The live view needs niri with patches that report the times of its frames.

![The live view after a session, with the latency, the late frames and their causes](images/live.png)

It can also show a single frame, and which step made it late:

![One late frame, with the time of each step](images/frame.png)
