# Stutter, delay and sound problems

This page helps you find out why osu!lazer stutters on Linux, reacts late or has sound problems.
The tools are part of [osu-perf](../README.md), a launcher for osu!. Most checks work with the official osu!, on any desktop. [How to start it](getting-started.md)

With the [patched osu! and the patched compositor](compositor.md), you get some extra checks, because both report what they do in each frame:

- The patched compositor reports when each frame reached the screen. The live view needs this, and it also works with the official osu!.
- The patched osu! reports its own steps, such as the game update, the drawing and the GPU. So the live view can say which step made a frame late.

## Find the reason

The doctor (`osu-perf doctor`) has more than 20 checks, and suggests a fix for most problems that it finds:

| Where | Checks | Examples |
|---|---|---|
| System | 17 | CPU and GPU clocks, power, heat, timers, kernel preemption, gamemode, night light, USB hubs |
| Running osu! | 4 | thread priorities, CPU cores, audio buffer, environment variables |
| Measured while you play | 4 | direct scanout (the display reads the frames of osu! without an extra copy), timing of the patched compositor, sound that cuts out, silence at the start of hit sounds |

During play, the live view records each late frame, says which part was slow, such as the CPU, the GPU, or the compositor,
and suggests what is wrong.
It cannot explain every stutter: some stay "unknown", and then the kernel traces of the doctor can help.

| Command | What it does |
|---|---|
| `osu-perf doctor` | checks the settings of the system and a running osu! |
| `osu-perf doctor --live` | shows the latency, the late frames, and their causes while you play |
| `osu-perf doctor --watch-sound` | traces the sound card to find why the sound cut out (needs root) |

Without an installation, this runs the doctor alone, which downloads much less than the launcher. Put arguments such as `--live` after `--`:

```console
nix run github:rszyma/osu-perf-launcher#doctor
nix run github:rszyma/osu-perf-launcher#doctor -- --live
```

The first `--live` compiles the live view, which takes a bigger download.

**No Nix?** The doctor also runs as a plain script, on any Linux distribution with Python. Only `--live` and `--watch-sound` need Nix:

```console
curl -fLO https://raw.githubusercontent.com/rszyma/osu-perf-launcher/main/nix/pkgs/osu-perf/doctor.py
python3 doctor.py
```

![The doctor, with its checks of the system and of osu!](../images/doctor.png)

"Launch with live view" in the menu of the launcher starts osu! together with the live view.
It keeps a recording of the last session, which you can open again or send to somebody who helps you.

![The live view after a session, with the latency, the late frames and their causes](../images/live.png)

It can also show a single frame, and which step made it late:

![One late frame, with the time of each step](../images/frame.png)

## Why stutters happen

In our experience, most stutters come from software and can be fixed there. The cause is a bug, or a default that does not fit games.
Often, a setting that fixes it already exists, but is off by default.

Examples that we found during this project:

| Where | What went wrong | Fix |
|---|---|---|
| osu! | garbage collections paused all threads for about 4.5 ms | a setting of .NET, which the patched osu! uses |
| Graphics driver (Mesa) | it freed spare buffers too soon, and each new one could cost a frame | a patch: "Patched Mesa" in the launcher |
| GPU driver | the GPU clocks down between frames, so each frame takes longer | a setting: the power level |
| Compositor | it started too early, which adds latency, or too late, which drops frames | a patch and a setting in the [patched compositor](compositor.md) |
| Linux, CPU clocks | the CPU clocks up slowly for short bursts of work | a setting: the CPU governor |
| Linux scheduler | on a busy CPU, osu! waits for other programs | a shorter time slice, which the patched osu! asks for |
| Linux, clock (TSC) | on 12 of 16 boots of our laptop, the kernel measured the fast clock of the CPU wrongly and used a slow one, so each look at the time took about a microsecond | kernel parameters, which depend on the computer |
| Night light (gammastep, redshift) | reported by a player: it can stop direct scanout, so the compositor draws each frame again | turn it off while you play |
| gamemode | it can limit osu! to a few CPU cores | a setting: `pin_cores=no` |

A computer that is too hot, or too slow for the game, also stutters. A low frame rate helps with both.

## Frame pacing stutters more on a badly configured system

[Frame pacing](low-frame-rate.md) is a part of the patched osu!: it draws one frame per refresh, and finishes it just before the display needs it.
If something holds osu! up for a millisecond or two, the frame can miss its refresh, and you see the previous one again.
At 1000 fps, a slightly older frame would be ready instead, so the same delay is harder to see.

After late frames, osu! starts to draw earlier. This hides small delays, but not a CPU that stays at a low clock or a driver that drops frames.
Most of these problems can be fixed, and the [doctor](#find-the-reason) looks for them.
