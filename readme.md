# osu-latency-tweaker

A wrapper for official osu-lazer on Linux, that reduces the audio latency of ALSA devices to absolute minimum (1-2 ms).

### Why does this exist?

To let people experience what osu!lazer feels like at its best, on both the audio and the game side.
The launcher cuts hit sound latency from about 20 ms to 1-2 ms of buffer.
The [source build](#build-from-local-osu-and-osu-framework-branches) goes further, with patches to osu and osu-framework:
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

Without getting into details:
it uses official osu-lazer appimage, extracts the files from the appimage, and finally patches the audio library file (libbass.so) used by osu to allow injecting custom audio initialization parameters.

### But why is this needed?

osu-lazer on Linux currently sets latency to 10ms-equivalent of period size (which equals to 441 samples @ 44100 hz), and 882 buffer size (twice the period size), for total of 20ms.
This is a "good default" meaning that it works on 99% of hardware.
But it on most modern hardware it's usually possible to go down to 128 (~2.8 ms) or even 64 samples (~1.4 ms).

When selected "Pipewire Server" in osu audio settings, this hardcoded 10ms is not a problem, because you can completely override it using a combination of `PIPEWIRE_ALSA` + `PIPEWIRE_QUANTUM` + `pw-cli s`/wireplumber (see https://github.com/ppy/osu-framework/issues/6647#issuecomment-4119317948 for instructions).

But when selecting your audio interface in osu settings, osu will grab that device for exclusive access (directly through ALSA).
This in principle is going to be more stable (less audio artifacts) than pipewire, and you might be able to set even lower latency while still being stable.
Until April 2026 there were no external tweaks available such as env variables, and you were basically stuck to the hardcoded 10ms.
Since then, osu has `OSU_TEMP_TESTING_BASS_CONFIG_DEV_PERIOD` ([See this PR](https://github.com/ppy/osu-framework/pull/6724)), but it shows a big warning on each game launch, and it can't set the sample rate.
This repo provides a hacky (but working) solution - provides a way to intercept calls that osu makes to libbass.so, which allows replacing the hardcoded 10 ms.
It also sets the sample rate, shows no warning, and works online with the official release (the launcher, not the source build).

### Won't I get banned for using it?

Probably not.
It doesn't read or write memory at runtime.
It doesn't tamper with the main binary, only the BASS lib.
No warranties though.

Osu devs previously said that they don't want people replacing shipped binaries.
It's probably because it's inconvenient for them to get false crash reports by people and in telemetry for bugs caused by bad patches / replacements.
This should go without saying, but if you experience any issues while using the patches from this repo, especially crashes or audio issues - don't report them to osu repository, instead open an issue here.

### How to install / use it?

1. 1 dependency is required - Nix (build tool) - available to download from https://nixos.org/download/.
2. On start, a menu lists your sound cards (ALSA devices). Pick the one you listen on.
   The launcher sets it as the audio device in osu's settings, so osu talks to the card directly (not through "Default", "Pipewire Server" or "Pulse Audio"). **This is important**! Otherwise your audio will break.
   If PipeWire runs, the launcher also turns that card "Off" in PipeWire while osu runs (the same as pavucontrol -> Configuration), because PipeWire keeps every card open. When osu exits, the card goes back to PipeWire. Desktop audio moves to your other cards while osu runs, so check their volume. If the launcher gets killed or crashes, turn the card back on in pavucontrol -> Configuration.
   To skip this step (e.g. to select "Pipewire Server" in game), pick `skip` at the bottom.
   Two more menus follow: the sample rate (`OSU_LATENCY_TWEAKER_FREQ`) and the period size (`OSU_LATENCY_TWEAKER_PERIOD`), with the latency of each period size. See step 4 for how to pick them. To use a value that is not on a list, type it and press Enter.
   Your picks are remembered, and the cursor starts on them next time. To skip a menu, set its variable. For the card, set `OSU_LATENCY_TWEAKER_CARD` to the card id from `aplay -l`, e.g. `DX1` (or `DX1,1` for device 1). Without a terminal (e.g. from a desktop shortcut), the remembered picks are used.
3. Run without installation: `OSU_LATENCY_TWEAKER_FREQ=44100 OSU_LATENCY_TWEAKER_PERIOD=-441 nix run --extra-experimental-features 'nix-command flakes' github:rszyma/osu-latency-tweaker`. This is just to see if it's working - it runs with the same latency params as osu.
4. If you confirm that it runs without issues, then read on, and tweak the environment variables to lower the latency. Pick first one from the table below that works for you without issues.

    Pick the highest frequency that your audio interface supports, and lowest period size that doesn't produce audio artifacts such a popping or crackling.
BTW, it doesn't make sense to me why higher sample rates in practice yield lower latency in osu, but measurements don't lie.

    **You should verify** that it indeed runs at requested frequency, otherwise it will just fallback to lower frequency with worse latency.
      - To verify, run: `cat /proc/asound/card*/pcm*/sub*/hw_params` while osu is running and check "rate" in the output.

   | Frequency | Setting | Latency (in theory<sup>2</sup>) | Latency (measured<sup>2</sup>) |
   |---|---|---:|---:|
   | 192000 Hz | `OSU_LATENCY_TWEAKER_FREQ=192000 OSU_LATENCY_TWEAKER_PERIOD=-256` | 2.7 ms | ~7.5 ms |
   | 192000 Hz | `OSU_LATENCY_TWEAKER_FREQ=192000 OSU_LATENCY_TWEAKER_PERIOD=-512` | 5.3 ms | — |
   | 192000 Hz | `OSU_LATENCY_TWEAKER_FREQ=192000 OSU_LATENCY_TWEAKER_PERIOD=-1024` | 10.7 ms | — |
   | 96000 Hz | `OSU_LATENCY_TWEAKER_FREQ=96000 OSU_LATENCY_TWEAKER_PERIOD=-128` | 2.7 ms | — |
   | 96000 Hz | `OSU_LATENCY_TWEAKER_FREQ=96000 OSU_LATENCY_TWEAKER_PERIOD=-256` | 5.3 ms | — |
   | 96000 Hz | `OSU_LATENCY_TWEAKER_FREQ=96000 OSU_LATENCY_TWEAKER_PERIOD=-512` | 10.7 ms | — |
   | 48000 Hz | `OSU_LATENCY_TWEAKER_FREQ=48000 OSU_LATENCY_TWEAKER_PERIOD=-64` | 2.7 ms | ~12 ms |
   | 48000 Hz | `OSU_LATENCY_TWEAKER_FREQ=48000 OSU_LATENCY_TWEAKER_PERIOD=-128` | 5.3 ms | — |
   | 48000 Hz | `OSU_LATENCY_TWEAKER_FREQ=48000 OSU_LATENCY_TWEAKER_PERIOD=-256` | 10.7 ms | — |

   <sup>1</sup> Calculated: `period_size / frequency * 1000 * 2` (2x because buffer size is 2x of period size)
   <br/>
   <sup>2</sup> Roundtrip latency of hitsounds on my system, from mouse click to capturing them with microphone. See [1][measurements-1],[2][measurements-2] for context.

   Note about `OSU_LATENCY_TWEAKER_PERIOD`: you may also set it to positive value e.g. `OSU_LATENCY_TWEAKER_PERIOD=5` for values in milliseconds, which will be auto-calculated into sample-size. For exact sample size set it to a negative value. Buffer size (which dictates final buffer latencies) is calculated for you underneath, and is always going to be 2x the period size.

1. (Optional) Now that the audio track is heard earlier, you may want to slightly adjust the global offset by a couple ms, to shift hit-objects to show faster too.

[measurements-1]: https://github.com/ppy/osu-framework/issues/6647#issuecomment-4114578725
[measurements-2]: https://github.com/ppy/osu-framework/issues/6647#issuecomment-4121944500

### Build from source with the performance patches

`osu-lazer-launcher-source` runs the same launcher with osu built from source,
from the `llm-perf-patches` branches of [rszyma/osu](https://github.com/rszyma/osu/tree/llm-perf-patches)
and [rszyma/osu-framework](https://github.com/rszyma/osu-framework/tree/llm-perf-patches), with the same libbass patch.

```sh
nix run github:rszyma/osu-latency-tweaker#osu-lazer-launcher-source
```

`flake.lock` pins the commits of both branches.
Run `nix flake update osu-src osu-framework-src` to build newer commits,
or `--override-input osu-src git+file:///path/to/osu?ref=branch` (and the same for `osu-framework-src`) to build other clones or branches.
Only committed changes are built.
After a change to the NuGet packages of either repo, update the NuGet lockfile with
`nix build .#osu-lazer-source-patched.fetch-deps && ./result nix/pkgs/osu-lazer-source-patched/deps.json`.

After the period size, the launcher asks for the update rate (`OSU_FRAMEWORK_MAXIMUM_FPS`):
the most update frames per second, and with an unlimited frame limiter also draw frames.
Unset, it is 1000 Hz, as in the release. At 2000 Hz, each update frame takes newer mouse input, at the cost of more CPU and GPU time.
The wrapper sets `DOTNET_GCgen0size=0x10000000` (no gen0 garbage collections during a map). Set it to override.

It is not an official build: no score submission, no multiplayer or spectating, no update checks and no crash reports.
It uses the same osu data directory as the release.

### Dev notes

Using `LD_PRELOAD` would be preferred (less invasive) than patching, and initially I wanted to use it, but couldn't make it work.
It just wouldn't replace the `BASS_Init` symbol.
At first I thought it was being blocked by osu code, but doesn't look like so.
It's not blocked by osu anticheat measures either, as it wouldn't work even with local osu builds.
