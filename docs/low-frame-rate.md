# Better VSync in osu!lazer - smooth and fast at low frame rates

Usually, low latency in osu! needs very many frames per second, most of which nobody sees.
[osu-perf](../README.md), a launcher and a set of patches for osu!lazer on Linux, does it with one frame per refresh of the display.
This is called frame pacing. It needs the [patched osu!](changes.md), and works best with the [patched compositor](compositor.md) (the program that draws the desktop):

- osu! draws one frame for each refresh of the display, as late as is safe.
- The compositor also waits, and shows the frame just before the refresh.
- Optionally, the compositor tells osu! its deadline, so osu! does not have to guess when to draw.

So the game can be smooth and have low latency at a low frame rate and on a display with a low refresh rate.
[Try it](compositor.md)

## The measurement

Frame pacing does not need a gaming PC or a fast display.
The numbers below come from a real 12-minute session on a laptop from 2021 for home and office use, not for games:
an HP 15s-eq1xxx with a Ryzen 5 4500U and its integrated graphics.
The display ran at only 45 Hz and osu! at only 45 frames per second,
with the patched osu! and the patched compositor ([niri](compositor.md)), on AC power (2026-12-24):

| | |
|---|---|
| Display | 45 Hz, one refresh is 22.2 ms |
| Frame rate | 45 frames per second |
| Typical time from the game update (osu! reads your input and moves everything) to the screen | 5.3 ms. Lower is better |
| [Stutters](stutter.md) (a frame came late, so the screen showed the old one again) | 26 in 12 minutes, or 0.08 % of the refreshes. Lower is better, 0 is perfect |

So the typical delay is about a quarter of one refresh.

This time does not include the keyboard, the mouse, and the response time of the display.

## A big win for laptops and other mobile devices

Fewer frames are less work, so the computer stays cooler and uses less power.
This matters most on laptops and mobile devices in general, such as handhelds and phones: they run on a battery, and when they get too hot, they clock down, which causes stutter.
We tested only a laptop so far, and our patches need Linux.

In the 45 Hz session on our laptop, the GPU needed 0.84 ms per frame. With that:

| Frames per second | The GPU is busy |
|---|---|
| 45, with frame pacing | about 4 % of the time |
| 1000, for low latency without frame pacing | about 84 % of the time |

This is a calculation from the time per frame. We did not measure the power and the heat yet.

## An integrated GPU is enough, and recommended

osu! can run with low latency on an integrated GPU, the one inside the CPU.
All results here come from integrated GPUs.

In the 45 Hz session on our laptop, the GPU typically needed 0.84 ms to draw a frame, and at most 1.08 ms for 99 % of the frames.
So with frame pacing, even an infinitely fast graphics card would save less than a millisecond on a typical frame.
A dedicated graphics card makes sense for osu! only if you want very many frames per second, and frame pacing removes the need for them.

If your computer has both, we recommend to run osu! on the integrated GPU, with the display connected to it:

- A dedicated graphics card uses more power, for almost no gain.
- If osu! runs on one GPU and the display is connected to the other, each frame has to be copied between them.
  In our test, this made the compositor start each frame more than 1 ms earlier, which adds as much latency.

The numbers of that test, on our desktop PC at 180 Hz with the display on the integrated GPU:

| osu! runs on | Work of the compositor per frame | It starts before the refresh by |
|---|---|---|
| the NVIDIA card (each frame is copied and composited) | about 1.65 ms | 2.6 to 3 ms |
| the integrated GPU (shown directly) | 0.03 to 0.2 ms | 1.15 to 1.3 ms |

## Why OpenGL, and not Vulkan?

So far, frame pacing works only with the OpenGL renderer of osu!. On Linux, this is the default. If you switched to Vulkan, switch back in osu!: Settings > Graphics > Renderer > Automatic.

Vulkan is not faster by itself. It gives a game more control over the graphics driver, which helps games that need a lot of CPU time to draw a frame, and only if they are written for it.
osu! draws simple 2D pictures: in our 45 Hz session, the GPU needed 0.84 ms per frame, so there is little left to win.
The input lag depends much more on when a frame starts than on how fast it is drawn, and that is what frame pacing changes.

Frame pacing for Vulkan is on our to-do list, as most of the code does not depend on OpenGL. We did not measure osu! with Vulkan against OpenGL yet.

## Tested hardware

So far, the frame pacing was tested on two computers.
Both run NixOS with its stock Linux 7.3 kernel, so no patched or real-time kernel is necessary, and the [patched niri](compositor.md):

| | Laptop | Desktop |
|---|---|---|
| Model | HP Laptop 15s-eq1xxx, from 2021 | custom built |
| CPU | AMD Ryzen 5 4500U (6 cores) | AMD Ryzen 9 9950X |
| GPU | AMD Radeon Vega, integrated in the CPU | AMD Radeon, integrated in the CPU |
| Display | the internal one, 1920x1080 at 45 Hz (a custom mode) | an external one on HDMI, 1920x1080 at 180 Hz and 60 Hz |

Intel GPUs, and displays connected to an NVIDIA card, are not tested yet.
Results from other hardware are welcome.
