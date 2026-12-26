# osu-perf

This is a research project about osu!lazer, mainly on Linux. Its goal is to find out what causes latency, especially compared to osu!stable.
It is broader than just osu!: it also diagnoses what causes stutter, which Linux settings relieve it, and which ones are mandatory for a stutter-free experience.

It also provides a patched osu!lazer. Its patches explore some of the most impactful changes that could make the game run smoothly and with low latency, even on potato computers.

One breakthrough discovered here is that *you don't need high fps for low latency*.
osu! already has a "VSync (low latency)" mode, but contrary to its name, it is not yet the best possible VSync. There is a [better way](docs/low-frame-rate.md).
It was tested on a 45 Hz monitor, with osu! at 45 fps, and the latency stayed low (!) ([see the results](docs/low-frame-rate.md), or [try it yourself](docs/compositor.md)).

## What the launcher can start

All of this comes in one launcher. It starts osu! in one of four configurations, with the official or the patched osu!, on your desktop or in our patched compositor (the program that draws the desktop).
The table compares only these four. The [tools of the launcher](#tools-in-every-configuration) come on top, in each of them.

| | Official osu! | Official osu! + patched compositor | Patched osu! | Patched osu! + patched compositor |
|---|---|---|---|---|
| **Total input lag on a 60 Hz display**\* | about 21 ms | about 6 ms | about 20 ms | **about 5 ms** |
| Frame rate it needs for that | 1000 fps | 1000 fps | **only 60 fps** | **only 60 fps** |
| GPU busy at that frame rate, on a laptop | 84 % | 84 % | **5 %** | **5 %** |
| Hit sounds, with exclusive ALSA | up to 20 ms sooner | up to 20 ms sooner | up to 20 ms sooner | up to 20 ms sooner |
| [Diagnoses what adds latency and stutter](docs/stutter.md) | doctor | doctor, and a live view of late frames | doctor | doctor, and a live view that also shows if the CPU or the GPU made a frame late |
| **Why pick it** | you want to find out what adds to your latency, and keep your osu! and your desktop as they are | the lowest input lag that you can get with the official osu! | you play on a laptop that is too slow for 1000 fps, or you want to save battery and keep it cool, and stay on your desktop | the lowest input lag of all, even on a slow laptop or on battery, if you can play without scores |
| Scores and pp | ✔ | ✔ | ✖ | ✖ |
| **How to start it** | [on any desktop](docs/getting-started.md) | [from a TTY console](docs/compositor.md) | [on a Wayland desktop](docs/getting-started.md) | [from a TTY console](docs/compositor.md) |

**But more fps means less input lag, right?** In the official osu!, yes. It draws frames without knowing when the display needs one, so only a very high frame rate makes sure that a fresh one is ready.
At 1000 fps on a 60 Hz display, you never see 940 of the 1000 frames.
The patched osu! draws only the 60 that you see, each one just before the display needs it. So they are about as fresh as at 1000 fps. [How it works](docs/low-frame-rate.md)

\* From the key press to the screen, without the keyboard and the display itself. These are estimates: we [measured 5.3 ms](docs/low-frame-rate.md) for the last column, on a laptop at 45 Hz, and added what each part costs in the others. Most other numbers are estimates too. If your computer cannot reach 1000 fps, the official osu! has more input lag than shown here.

"On your desktop" (the first and the third column) is for a compositor that draws right after each refresh. [GNOME and KDE draw later](docs/compositor.md#other-compositors), so they have less input lag than that.
[What makes the difference, part by part](docs/changes.md)

### Tools in every configuration

- **The doctor.** It runs more than 20 checks on your system and osu!, tells you what matters for low latency on Linux, and suggests fixes. It also runs [without Nix](docs/stutter.md). [What it checks](docs/stutter.md)
- **Exclusive ALSA.** osu! plays straight to your sound card, without the sound server of the desktop, with [alsaforce](https://github.com/rszyma/alsaforce), so hit sounds come up to 20 ms sooner. Other programs cannot use that sound card while you play.
- **A patched graphics driver (Mesa),** for fewer dropped frames in fullscreen on AMD GPUs. It is off by default, and takes 5 to 20 minutes to compile.

## How to start

There is no .exe to download, and nothing to install except [Nix](https://nixos.org/). One command downloads and starts everything.
[Getting started](docs/getting-started.md) has all steps.
You can start the launcher in two places, and pick the official or the patched osu! in both.

**Not sure? Start on your desktop, and open the doctor first.** It shows what adds to your latency, and changes nothing.

### 1. On your desktop

```console
nix run github:rszyma/osu-perf-launcher
```

In the menu, pick an osu!. For faster hit sounds, open "Sound" there, and pick your sound card. [More about it](docs/getting-started.md)

![The menu of the launcher, with the settings and Launch](images/launcher.png)

### 2. In the patched compositor, for the lowest latency

Press Ctrl+Alt+F2, log in, and run:

```console
nix run github:rszyma/osu-perf-launcher#tty
```

It starts the same launcher in the [patched compositor](docs/compositor.md), next to your desktop. The first start takes some minutes to compile.
With the official osu!, you can submit scores and get pp as usual, and still get the largest gain, the one from the compositor.

The live view shows the latency while you play, and why a frame was late:

![The live view after a session, with the latency, the late frames and their causes](images/live.png)

### If you pick the patched osu!

> [!WARNING]
> With the patched osu!, you get no pp and cannot submit scores.
> I have no plans for it to compete with the official osu!.
> It exists only so that players can see how much better osu! could work if the osu! devs put a bit more effort into performance.
> The optimizations were found and written by an LLM, but I directed the work and stayed in the loop.

## Good to know

- **Frame pacing stutters more on a badly configured system,** because each frame has little spare time. Most causes are software and can be fixed. [How to find them](docs/stutter.md)
- **Keep osu! on OpenGL, the default on Linux.** Frame pacing does not work with Vulkan yet, and Vulkan does not make osu! faster by itself. [Why](docs/low-frame-rate.md#why-opengl-and-not-vulkan)
- **We hope that the ideas get into the official osu! one day.** The patches cannot, as they are. [What is in the way](docs/changes.md#will-these-patches-get-into-osu-and-niri)

## Documentation

| Page | What is in it |
|---|---|
| [Getting started](docs/getting-started.md) | the steps from installing Nix to playing |
| [The patched compositor (niri)](docs/compositor.md) | how to start it, its shortcuts and settings, and how it compares to GNOME, KDE and others |
| [Changes](docs/changes.md) | each patch, what it does, how much it helps, and whether scores count with it |
| [Low frame rate](docs/low-frame-rate.md) | how 45 fps can have low latency, why an integrated GPU is enough, the tested hardware |
| [Stutter, delay and sound problems](docs/stutter.md) | the doctor, the live view, and what causes stutter |

Thanks to [n0x86](https://github.com/xxrgo), whose [lazer fork](https://github.com/xxrgo/lazer-input-and-audio) gave us the ideas for two patches: drawing the cursor at its newest position, and judging a tap with the current song time.

This project is not affiliated with osu! or ppy.
