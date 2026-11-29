# osu-perf-launcher

A launcher for osu!lazer on Linux that cuts the audio latency of a sound card to 1-2 ms,
with an osu!lazer build from source with performance patches.

### Why does this exist?

To let people experience what osu!lazer feels like at its best, on both the audio and the game side.
The launcher cuts hit sound latency from about 20 ms to 1-2 ms of buffer.
The [source build](#the-source-build) goes further, with patches to osu and osu-framework:
input reaches the game as soon as it arrives,
hit sounds start without waiting for the next audio frame,
gameplay makes almost no garbage (so no collection pauses within a map),
at most one frame waits on the GPU,
and the game threads get the CPU sooner when it is busy.

The source build is an offline client.
The osu! servers do not know its executable, so scores are not submitted (no pp), and there is no multiplayer or spectating.
It is not a way to gain anything, but a demo of what the official client could be.
Players should know that they could be getting this.

It is also a message to ppy.
Players have said for years that lazer feels worse than stable in latency and performance.
Some of the fixes are small, and help was offered.
For example, a setting for the audio latency [was first proposed in 2020](https://github.com/ppy/osu-framework/pull/4008) and closed.
A way to set it [went in only in 2026](https://github.com/ppy/osu-framework/pull/6724), as a testing variable that warns on each launch.
Outside contributors can be right too, and their work is worth listening to.

### How does this work?

The launcher runs osu!lazer with [alsaforce](https://github.com/rszyma/alsaforce),
which forces the sample rate, period and buffer size of the sound card that osu opens.
The game files are not modified.

By default, osu!lazer on Linux uses a 10 ms period (441 frames at 44100 Hz) and a 20 ms buffer for a sound card.
This works on almost all hardware,
but most modern cards can go down to 128 frames (2.9 ms at 44100 Hz) or even fewer.
osu! has `OSU_TEMP_TESTING_BASS_CONFIG_DEV_PERIOD` ([see this PR](https://github.com/ppy/osu-framework/pull/6724)),
but it shows a warning on each launch, cannot set the sample rate, and keeps the buffer at 1 ms or more.

This only affects osu! when it plays on the sound card directly (ALSA),
not through "Default", "Pipewire Server" or "Pulse Audio".
For PipeWire, set the quantum instead (see https://github.com/ppy/osu-framework/issues/6647#issuecomment-4119317948).

### Won't I get banned for using it?

Probably not.
It does not read or write the memory of the game, and does not modify any of its files.
No warranties though.

If you have issues while using this launcher, especially crashes or audio issues, don't report them to the osu repository.
Open an issue here instead.

### How to install / use it?

1. Install Nix (a build tool) from https://nixos.org/download/.
2. Run the launcher:

   ```sh
   nix run --extra-experimental-features 'nix-command flakes' github:rszyma/osu-perf-launcher
   ```

3. A menu lists your sound cards (ALSA devices). Pick the one you listen on.
   The launcher sets it as the audio device in osu's settings, so osu talks to the card directly.
   **This is important**! Otherwise the settings below have no effect.
   If PipeWire runs, the launcher also turns that card "Off" in PipeWire while osu runs (the same as pavucontrol -> Configuration), because PipeWire keeps every card open.
   When osu exits, the card goes back to PipeWire.
   Desktop audio moves to your other cards while osu runs, so check their volume.
   If the launcher gets killed or crashes, turn the card back on in pavucontrol -> Configuration.
   To skip this step (e.g. to select "Pipewire Server" in game), pick `skip` at the bottom.
4. Three more menus follow: the sample rate, the period size and the buffer size, with the length of each.
   To use a value that is not on a list, type it and press Enter.
   Your picks are remembered, and the cursor starts on them next time.
   Without a terminal (e.g. from a desktop shortcut), the remembered picks are used.
5. Check that the card got what you picked: run `cat /proc/asound/card*/pcm*/sub*/hw_params` while osu plays, and look at `rate`, `period_size` and `buffer_size`.
   A rate that the card does not support falls back to another one, which can be worse.
6. Lower the buffer until the audio crackles or pops, then go one step back.
   It can crackle only under CPU load, and as rarely as once a minute or two, so play a few full maps before you keep a setting.
7. (Optional) Now that the music is heard earlier, you may want to adjust the universal offset by a couple ms.

To skip a menu, set its variable:

| Variable | Menu | Example |
|---|---|---|
| `OSU_PERF_LAUNCHER_CARD` | sound card: the card id from `aplay -l`, with an optional device, or `skip` | `DX1`, `DX1,1` |
| `ALSAFORCE_RATE` | sample rate, in Hz | `192000` |
| `ALSAFORCE_PERIOD` | period size, in frames | `64` |
| `ALSAFORCE_BUFFER` | buffer size, in frames | `128` |
| `OSU_FRAMEWORK_MAXIMUM_FPS` | update rate, in Hz | `2000` |

Some settings to start from:

| Settings | Buffer latency | Latency (measured<sup>1</sup>) |
|---|---:|---:|
| `ALSAFORCE_RATE=192000 ALSAFORCE_PERIOD=256 ALSAFORCE_BUFFER=512` | 2.7 ms | ~7.5 ms |
| `ALSAFORCE_RATE=96000 ALSAFORCE_PERIOD=128 ALSAFORCE_BUFFER=256` | 2.7 ms | — |
| `ALSAFORCE_RATE=48000 ALSAFORCE_PERIOD=64 ALSAFORCE_BUFFER=128` | 2.7 ms | ~12 ms |
| `ALSAFORCE_RATE=48000 ALSAFORCE_PERIOD=128 ALSAFORCE_BUFFER=256` | 5.3 ms | — |

<sup>1</sup> Roundtrip latency of hit sounds on one system, from a mouse click to capturing them with a microphone.
See [1][measurements-1], [2][measurements-2] for context.

[measurements-1]: https://github.com/ppy/osu-framework/issues/6647#issuecomment-4114578725
[measurements-2]: https://github.com/ppy/osu-framework/issues/6647#issuecomment-4121944500

### Other osu builds (`osu-run`)

The launcher is a wrapper around `osu-run`, which runs any osu command with the same menus.
To use it with another build, e.g. the official release from nixpkgs:

```sh
nix run github:rszyma/osu-perf-launcher#osu-run -- osu-lazer
```

The menus and remembered picks are the same as for the launcher.
The update rate only has an effect on the source build.

### The source build

The launcher runs osu built from source,
from the `llm-perf-patches` branches of [rszyma/osu](https://github.com/rszyma/osu/tree/llm-perf-patches)
and [rszyma/osu-framework](https://github.com/rszyma/osu-framework/tree/llm-perf-patches).

`flake.lock` pins the commits of both branches.
Run `nix flake update osu-with-patches osu-framework-with-patches` to build newer commits,
or `--override-input osu-with-patches git+file:///path/to/osu?ref=branch` (and the same for `osu-framework-with-patches`) to build other clones or branches.
Only committed changes are built.
After a change to the NuGet packages of either repo, update the NuGet lockfile with
`nix build .#osu-lazer-source-patched.fetch-deps && ./result nix/pkgs/osu-lazer-source-patched/deps.json`.

After the buffer size, the launcher asks for the update rate (`OSU_FRAMEWORK_MAXIMUM_FPS`):
the most update frames per second, and with an unlimited frame limiter also draw frames.
Unset, it is 1000 Hz, as in the release. At 2000 Hz, each update frame takes newer mouse input, at the cost of more CPU and GPU time.

It is not an official build: no score submission, no multiplayer or spectating, no update checks and no crash reports.
It uses the same osu data directory as the release.

The launcher sets `DOTNET_GCgen0size=0x10000000` (no gen0 garbage collections during a map). Set it to override.

### History

The launcher started in [osu-latency-tweaker](https://github.com/rszyma/osu-latency-tweaker),
which patched the BASS library of osu!lazer to set the period and sample rate.
alsaforce replaced that patch.
