# The patched compositor (niri)

[osu-perf](../README.md) is a launcher and a set of patches that give osu!lazer on Linux less input lag. One part of it is a patched compositor.

The compositor is the program that draws the desktop. It takes the finished frames of osu! and puts them on the screen, so it adds input lag of its own.
Many compositors draw right after a refresh. The picture then waits almost a full refresh before you see it: about 16 ms at 60 Hz.

We patched [niri](https://github.com/niri-wm/niri), a small compositor for Linux, in two ways:

- **It draws just before the refresh.** That is about 15 ms less input lag at 60 Hz, or 4 ms at 180 Hz, than niri without the patches.
- **It tells osu! when each frame has to be ready,** so the patched osu! can start each frame as late as possible.

It works with the official osu! too. You then get only the first gain, but you can submit scores and get pp as usual.

## Start it

Start it from a TTY console (a text login outside your desktop), not from a terminal on your desktop. Your desktop keeps running next to it, and nothing gets installed.
You need Nix, which downloads and runs it. [How to install Nix](getting-started.md)

1. Press Ctrl+Alt+F2. A black screen with a login prompt opens. If not, try F3 to F6.
2. Log in with your user name and password. The password stays invisible while you type.
3. Run this command. The first start takes some minutes:

   ```console
   nix run github:rszyma/osu-perf-launcher#tty
   ```

   The `#tty` at the end starts the launcher in the patched compositor. Without it, the launcher starts on your desktop.

4. In the menu of the launcher, [pick an osu!](getting-started.md): the patched one for the lowest input lag, or an official one to submit scores and get pp. Then press Enter on "Launch".
5. To go back to your desktop, close the launcher and press Ctrl+Alt+F1. On some systems it is another F key, often F2 or F7.

You can also switch between the two while both run, with the same keys.

## Shortcuts

Super is the Windows key. The launcher also shows the shortcuts at the bottom of its screen:

| Shortcut | Action |
|---|---|
| Super+Enter | open a terminal, for example to run `osu-perf doctor --live` next to osu!, which [shows why frames are late](stutter.md) |
| Alt+Tab | switch between osu!, the launcher and the terminal |
| Super+Shift+E | quit the compositor and everything in it |
| Super+Shift+/ | show all shortcuts |

## Settings

The built-in config of the patched compositor turns mouse acceleration, animations and gaps off, and uses the highest refresh rate of each monitor.
With several monitors, the launcher and osu! open on the fastest one, and the others stay on.
To change something, write [niri settings](https://github.com/niri-wm/niri/wiki/Configuration:-Introduction) into `~/.config/osu-perf/niri.kdl`:

```kdl
output "DP-1" {
    mode "1920x1080@144"
}
```

If that file has an `output`, the launcher does not change the refresh rate of any monitor.
To pick the monitor yourself, put `focus-at-startup` into its `output`.

## Graphics driver

The patched compositor and osu! need a graphics driver that fits Nix. Which one they use depends on your system:

| System | Driver |
|---|---|
| NixOS | the one of your system |
| other Linux, AMD or Intel GPU | [Mesa](https://www.mesa3d.org/) (the usual graphics driver of Linux) from Nix, which the first start downloads. Only tested in a virtual machine so far |
| other Linux, only an NVIDIA GPU | needs the [GPU support of Home Manager](https://github.com/nix-community/home-manager/blob/master/docs/manual/usage/gpu-non-nixos.md) (`targets.genericLinux.gpu.enable = true`). Not tested |

## Other compositors

Many compositors draw just before the refresh already, so you gain less if you come from one of these:

| Compositor | Draws late |
|---|---|
| GNOME (Mutter) | [yes, by itself](https://gitlab.gnome.org/GNOME/mutter/-/merge_requests/1762) |
| KDE Plasma (KWin) | [yes, by itself](https://planet.kde.org/xavers-blog-2024-06-24-fixing-kwins-performance-on-old-hardware), and earlier when its render times vary |
| Sway | only if you set [`max_render_time`](https://man.archlinux.org/man/sway-output.5) |
| Hyprland | no |
| niri without our patches | no |

The 15 ms at the top of this page are the gain over a compositor that does not draw late.
As far as we know, only our patched niri also tells osu! when each frame has to be ready. In the others, the patched osu! learns it from late frames.
We did not measure osu! in the others.

[Why our patches are not in niri](changes.md#will-these-patches-get-into-osu-and-niri)
