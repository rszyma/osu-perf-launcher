# Getting started

[osu-perf](../README.md) starts osu!lazer on Linux with less input lag and less stutter.
It works with the official osu!. For the lowest latency, it also has experimental patches for osu! and for the compositor (the program that draws the desktop).
This page has all steps, from installing Nix to playing.

## Requirements

- Linux on a 64-bit Intel or AMD processor. On ARM, such as a Raspberry Pi, only the [doctor](stutter.md) works
- a Wayland desktop, if you want [frame pacing](low-frame-rate.md) (low latency at a low frame rate, only in the patched osu!)

You do not need a gaming PC or a fast display.

## 1. Install Nix

Nix downloads and runs programs without installing them into your system. It works on any Linux distribution, next to its own package manager.
[Install it](https://nixos.org/download/), and turn on two features which osu-perf uses:

```console
mkdir -p ~/.config/nix
echo "extra-experimental-features = nix-command flakes" >> ~/.config/nix/nix.conf
```

## 2. Start the launcher

```console
nix run github:rszyma/osu-perf-launcher
```

This does not install anything. After a download, the menu of the launcher opens in the terminal.

## 3. Pick an osu! and play

Open "osu!" in the menu, pick one, and press Enter on "Launch":

| Build | Scores and pp |
|---|---|
| system osu!, which you have installed | yes |
| lazer-tracking, ppy's official build of the newest release, [packaged for Nix](https://github.com/rszyma/lazer-tracking) | yes |
| patched osu!, which takes 1 to 2 minutes to compile | no |

### The setting that gains the most: sound

There's up to 20 ms hit sound latency to gain compared to default osu audio.
The launcher allows selecting exclusive ALSA, where osu! plays straight to your sound card.
It works with the official osu! too, and needs no compiling.
To apply, open "Sound" in the menu, and pick your sound card as "ALSA device".

The launcher picks a 5.8 ms buffer by default, instead of the 20 ms of osu!.
This should work on almost all computers, as long as the system is set up well. To check your system for issues, open "Doctor" in the menu.

- **If the sound crackles,** osu! needs more time to deliver it: set "Buffer" one step higher, to 8.7 ms. `osu-perf doctor --watch-sound` can [find the reason](stutter.md).
- **If nothing crackles in a few full maps,** set "Period size" one step lower, to 64 frames. That halves the buffer to 2.9 ms. A good sound card can go much further. On my PC, a Topping DX1 USB DAC works with 8 frames, which is less than 0.4 ms.

Other programs cannot use that sound card while you play.

If you do not pick a sound card, osu! plays through [PipeWire](https://pipewire.org/) (the sound server of most Linux desktops) as usual.

![The settings for sound, with the sound card, the period size and the buffer](../images/sound.png)

### The other settings

You can leave them as they are. Move to a setting, and the menu explains it below the list. These are the ones for frames and input:

![The settings for frames and input, at their defaults](../images/settings.png)

## 4. Try the patched compositor

The patched compositor draws the desktop just before each refresh. It gives the lowest latency, with the official osu! too, and you do not have to install it.
You start it from a TTY console, next to your desktop. [All steps](compositor.md)

## If it stutters

Open "Doctor" in the menu. It lists what is wrong and how to fix it. [More about stutter](stutter.md)

## Remove everything

This removes the launcher and everything that it downloaded. Your osu! data stays, and so does Nix:

```console
rm -r ~/.local/state/osu-perf-launcher
nix-collect-garbage
```
