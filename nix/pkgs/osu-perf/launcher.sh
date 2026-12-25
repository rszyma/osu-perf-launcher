# Usage: osu-perf [--profile NAME] [--hold] [OSU ARGS...]
#        osu-perf doctor [--json] [--pid PID]
#        osu-perf doctor --live [ARGS...]  (the launcher's screen starts it together with osu)
#        osu-perf doctor --watch [--slow US] [--all]
#        osu-perf doctor --watch-sound
#
# Shows on one screen how to build osu and its latency settings, builds osu
# with the system's nix from the flake $SELF_FLAKE (the one of the package),
# and runs it. The runtime part: points osu at
# the picked ALSA playback device, takes its card from PipeWire, and runs osu
# with alsaforce ($ALSAFORCE), which forces the sample rate, period and buffer on
# the device. The card goes back to PipeWire when the game exits.
#
# These variables fix their setting:
#   OSU_PERF_LAUNCHER_CARD=ID[,DEV]  (e.g. DX1 or DX1,0; skip to not set one)
#   OSU_PERF_LAUNCHER_CARD_PROFILE=current|name:NAME (PipeWire's profile of the card)
#   OSU_PERF_LAUNCHER_VOLUME=1..100|desktop (the card's volume while osu runs)
#   ALSAFORCE_RATE=HZ                (e.g. 192000)
#   ALSAFORCE_PERIOD=FRAMES          (e.g. 64)
#   ALSAFORCE_BUFFER=FRAMES          (e.g. 128; else the picked periods × period)
#   OSU_FRAMEWORK_MAXIMUM_FPS=HZ     (e.g. 2000)
#   OSU_FRAMEWORK_KEY_DELAY=0..20    (in ms, e.g. 0.5; 0 registers keys at once)
#   OSU_FRAMEWORK_LATE_CURSOR=1|0    (1: draws the cursor at the newest mouse position)
#   OSU_FRAMEWORK_FRAME_PACING=1|0
#   OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS=1..8
#   OSU_FRAMEWORK_FRAME_PACING_DEADLINE=1|0
#   OSU_FRAMEWORK_FRAME_LOG=FILE     (osu writes the times of its frames to it)
#   OSU_PERF_LAUNCHER_GAMEMODE=1|0   (1: start osu with gamemoderun)
#   OSU_PERF_LAUNCHER_PREFIX=COMMAND (e.g. mangohud; osu's command goes after it)
# The flake output "tty" sets these:
#   OSU_PERF_LAUNCHER_DEFAULT_OSU=path|release|source (until one is remembered)
#   OSU_PERF_LAUNCHER_KEYS=TEXT      (the keys of the compositor, shown below the menu)
# Without a terminal, the remembered picks are used: osu gets built with them
# (the log goes to the state directory), and the audio device must be
# remembered (or set) and plugged in.

case "${1:-}" in
  doctor)
    shift
    exec "$DOCTOR" "$@"
    ;;
  -h | --help)
    echo "usage: osu-perf [--profile NAME] [OSU ARGS...]"
    echo "                pick the build and settings, then build and run osu;"
    echo "                each profile keeps its own picks (a new name starts with the defaults)"
    echo "       --hold   after a failure, wait for Enter before closing the terminal"
    echo "       osu-perf doctor [--json] [--pid PID]"
    echo "                check the system and a running osu for latency settings"
    echo "       osu-perf doctor --live [ARGS...]"
    echo "                show the latency and stutters of a running osu while you play"
    echo "       osu-perf doctor --watch [--slow US] [--all]"
    echo "                trace page flips during play: misses, slow kernel commits and their causes"
    echo "       osu-perf doctor --watch-sound"
    echo "                trace the sound card during play: why the sound cut out"
    exit 0
    ;;
esac

# The directory and the card file keep the launcher's old names, so earlier picks stay.
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher"
# osu's own sample rate and period (in ms), and osu-framework's update rate.
# They stay when the variables are not set.
DEFAULT_RATE=44100
DEFAULT_PERIOD_MS=10
DEFAULT_UPDATE_RATE=1000
# The launcher's period size for a picked card, in frames at osu's sample rate. With osu's own,
# the buffer stays at 20 ms, and exclusive ALSA gains little.
CARD_PERIOD=128
# osu-framework keeps its settings, the audio device among them, here.
FRAMEWORK_INI="${XDG_DATA_HOME:-$HOME/.local/share}/osu/framework.ini"
# The frame log of the Frame log row. osu empties it at each start.
FRAME_LOG="${XDG_CACHE_HOME:-$HOME/.cache}/osu-perf/frames.jsonl"
LAST_SESSION="${FRAME_LOG%/*}/last-session.jsonl"

info() { printf 'osu-perf: %s\n' "$*" >&2; }
die() {
  info "$*"
  exit 1
}

# A path with ~ for the home directory.
tilde() { if [[ $1 == "$HOME"/* ]]; then echo "~${1#"$HOME"}"; else echo "$1"; fi; }

have_terminal() { [ -t 0 ] && [ -t 2 ]; }

# --profile NAME picks the profile; --hold keeps the terminal open after a
# failure, for starts from a desktop entry. The other arguments go to osu.
PROFILE_ARG="" HOLD="" NO_HOLD=""
PROFILE_PICKED=0 # 1 once a profile is picked on the screen
while [ "$#" -gt 0 ]; do
  case "$1" in
    --profile)
      [ "$#" -ge 2 ] || die "--profile needs a name"
      PROFILE_ARG="$2"
      shift 2
      ;;
    --profile=*)
      PROFILE_ARG="${1#--profile=}"
      shift
      ;;
    --hold)
      HOLD=1
      shift
      ;;
    *) break ;;
  esac
done

# A desktop notification, for starts without a terminal.
notify() {
  if command -v notify-send >/dev/null; then notify-send -a osu-perf "$@" || true; fi
}

# --- sound cards ------------------------------------------------------------

# One line per playback device, tab-separated:
# "<card id>,<device>  <card number>  <BASS device name>".
# BASS names a device "<card name>: <pcm name>", the bracketed parts of:
#   card 3: DX1 [DX1], device 0: USB Audio [USB Audio]
# Read it to the end: where SIGPIPE is ignored, as in systemd services, stopping earlier gives errors.
list_devices() {
  local line re='^card ([0-9]+): ([^ ]+) \[([^]]*)\], device ([0-9]+): .* \[([^]]*)\]$'
  aplay -l 2>/dev/null | while IFS= read -r line; do
    [[ $line =~ $re ]] || continue
    printf '%s,%s\t%s\t%s: %s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[4]}" \
      "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]}"
  done
}

# Filled once: key -> BASS name, and the keys in the order of aplay -l.
declare -A DEVICE_NAME=()
DEVICE_KEYS=()
while IFS=$'\t' read -r key _ name; do
  DEVICE_NAME[$key]="$name"
  DEVICE_KEYS+=("$key")
done < <(list_devices)

# --- settings ---------------------------------------------------------------
# Values are text, as in the remembered files: "unset" leaves osu's own value.

BUILD_IDS=(osu osu_src fw_src mesa mesa_trim mesa_scanout)
RUNTIME_IDS=(video device cardprofile volume rate period periods latecursor update keydelay pacing slots fresh deadline framelog gamemode prefix)
IDS=("${BUILD_IDS[@]}" "${RUNTIME_IDS[@]}")
declare -A TITLE=(
  [osu]="osu" [osu_src]="osu source" [fw_src]="Framework source"
  [mesa]="Patched Mesa" [mesa_trim]="Mesa stutter fix" [mesa_scanout]="Mesa direct scanout fix"
  [device]="ALSA device" [cardprofile]="Card profile" [volume]="Volume" [rate]="ALSA sample rate" [period]="ALSA period size" [periods]="ALSA buffer"
  [video]="Display protocol" [update]="Update rate" [keydelay]="Key delay" [pacing]="Frame pacing" [slots]="Frames per refresh"
  [latecursor]="Late cursor" [fresh]="Fresh input" [deadline]="Compositor deadline" [framelog]="Frame log" [gamemode]="Gamemode" [prefix]="Command prefix"
)
declare -A WHAT=(
  [osu]="osu build" [osu_src]="osu source" [fw_src]="framework source"
  [mesa]="patched Mesa" [mesa_trim]="Mesa stutter fix" [mesa_scanout]="Mesa direct scanout fix"
  [device]="audio device" [cardprofile]="card profile" [volume]="volume" [rate]="sample rate" [period]="period size" [periods]="buffer size in periods"
  [video]="display protocol" [update]="update rate" [keydelay]="key delay" [pacing]="frame pacing" [slots]="frames per refresh"
  [latecursor]="late cursor" [fresh]="fresh input" [deadline]="compositor deadline" [framelog]="frame log" [gamemode]="gamemode" [prefix]="command prefix"
)
# The titles in the rows of the screen, where settings which only apply with the row above show as
# parts of it.
declare -A ROW_TITLE=([cardprofile]="  Card profile" [volume]="  Volume" [rate]="  Sample rate" [period]="  Period size" [periods]="  Buffer" [mesa_trim]="  Stutter fix" [mesa_scanout]="  Direct scanout fix" [slots]="  Frames per refresh"
  [fresh]="  Fresh input" [deadline]="  Compositor deadline")
# The pages of the screen, in the order of its rows, and the settings on each.
PAGES=(game graphics sound input extras)
declare -A PAGE_TITLE=([game]="osu!" [graphics]="Graphics" [sound]="Sound" [input]="Frames and input" [extras]="Extras")
declare -A PAGE_IDS=(
  [game]="osu osu_src fw_src"
  [graphics]="video mesa mesa_trim mesa_scanout"
  [sound]="device cardprofile volume rate period periods"
  [input]="pacing slots fresh deadline latecursor update keydelay"
  [extras]="gamemode framelog prefix"
)
# The variables which fix a setting. The build settings have none; ALSAFORCE_BUFFER
# fixes the periods (see load).
declare -A ENV_VAR=(
  [device]=OSU_PERF_LAUNCHER_CARD [cardprofile]=OSU_PERF_LAUNCHER_CARD_PROFILE [volume]=OSU_PERF_LAUNCHER_VOLUME [rate]=ALSAFORCE_RATE [period]=ALSAFORCE_PERIOD
  [video]=SDL_VIDEO_DRIVER [update]=OSU_FRAMEWORK_MAXIMUM_FPS [keydelay]=OSU_FRAMEWORK_KEY_DELAY [pacing]=OSU_FRAMEWORK_FRAME_PACING
  [slots]=OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS [deadline]=OSU_FRAMEWORK_FRAME_PACING_DEADLINE
  [latecursor]=OSU_FRAMEWORK_LATE_CURSOR [fresh]=OSU_FRAMEWORK_FRAME_PACING_WAKE_UPDATE [framelog]=OSU_FRAMEWORK_FRAME_LOG
  [gamemode]=OSU_PERF_LAUNCHER_GAMEMODE [prefix]=OSU_PERF_LAUNCHER_PREFIX
)
# The files of the remembered picks.
declare -A FILE=(
  [osu]=osu [osu_src]=osu-source [fw_src]=framework-source
  [mesa]=mesa-fix [mesa_trim]=mesa-stutter-fix [mesa_scanout]=mesa-scanout-fix
  [device]=soundcard [cardprofile]=card-profile [volume]=volume [rate]=rate [period]=period [periods]=periods
  [video]=display-protocol [update]=update-rate [keydelay]=click-delay [pacing]=frame-pacing [slots]=pacing-slots
  [latecursor]=late-cursor [fresh]=pacing-fresh-input [deadline]=pacing-deadline [framelog]=frame-log [gamemode]=gamemode [prefix]=command-prefix
)
# The values which can be typed in. Values outside these ranges fail in the
# driver or crackle loudly.
declare -A RANGE=(
  [volume]="1..100 %" [rate]="8000..384000 Hz" [period]="8..8192 frames" [periods]="2..16 periods"
  [update]="60..10000 Hz" [keydelay]="0..20 ms" [slots]="1..8"
)
declare -A HELP=(
  [mesa]="Building it takes 5-20 minutes.
It comes from a pinned nixpkgs, so it rebuilds rarely, and its version can be older than the system's Mesa. That does no harm:
it brings its own libraries, and the kernel and the compositor interfaces are stable. To measure a fix, compare it with both fixes off
(stock Mesa of the same version), not with this row off (the system's Mesa)."
  [mesa_trim]="Mesa frees spare buffers after 20 frames, and each new buffer costs a copy
on its first direct scanout, which can make the compositor miss a vblank. With the fix, spare buffers stay until unused for 60 s."
  [mesa_scanout]="It helps with compositors with linux-dmabuf v6 (e.g. niri), whose hints Mesa ignores, and with AMD iGPUs without
displayable DCC.
Without it, the compositor can composite each frame of fullscreen osu on Wayland."
  [device]="A picked card is set as osu's output device before it starts, and PipeWire lets go of the card while osu runs.
Nothing else can play on it until the game closes.
The rows below need a picked card."
  [cardprofile]="The same profiles as in pwvucontrol or pavucontrol. A profile picks the outputs of the card, such as its headphone jack, and sets
its switches and volumes. osu plays on the card directly, but these stay as the profile left them, so a wrong one can also mute osu.
A profile picked here is turned on before osu takes the card, and comes back when the game closes, also if another one was on before.
At current, the card keeps the profile which it has when osu starts."
  [volume]="The volume keys of the desktop do not reach osu: they work through PipeWire, which lets go of the card while osu runs.
At the desktop volume, the card stays at the volume it had before osu started. A percentage sets the card's own volume
controls to the same loudness as that percentage on the desktop (PipeWire's scale: 50% is -18 dB). Outputs which are muted,
such as the speakers while headphones are plugged in, stay muted. PipeWire sets the desktop volume again when the game closes.
Cards with a volume knob of their own, such as many USB DACs, often have no volume control for the system: there it does nothing."
  [rate]="Most audio latency comes from the period and buffer rows. The rate changes latency only inside the card: its converters
delay sound by a fixed number of samples, which a higher rate makes shorter, by half a millisecond at most. Many cards run at one
rate inside and convert the others, so there a higher rate gains nothing.
A higher rate costs more: osu mixes more samples and a USB card moves more data, so a short period starts to crackle sooner, and
a longer period to stop it adds more latency than the rate can save.
A period of the same number of frames is shorter at a higher rate. That is only a shorter period, which the period row gives at any rate.
A rate the card does not support falls back to another one, which can be worse
(\`osu-perf doctor\` shows the rate the card got while osu runs). If unsure, keep 44100 Hz."
  [period]="The game writes audio once per period. Shorter periods give it less time to write the next one.
The latency comes from the buffer (the row below), a whole number of periods.
At the osu default, osu keeps its own period and a buffer of 20 ms, and the buffer row does not apply."
  [periods]="The buffer, in periods of the period size above. osu keeps it nearly full, so hit sounds wait about its length.
Crackles can come only under CPU load, and as rarely as once a minute or two: play a few full maps before you keep a setting. Almost all cards need at least 2: with 1 there is nothing to play while
the game writes."
  [video]="Without this setting the release lets its SDL pick, which can be X11 even on Wayland. X11 is mainly to compare, and a fallback when Wayland breaks.
The patched Mesa and the frame pacing apply only on Wayland: on X11, osu uses GLX with the system's Mesa."
  [update]="Input waits less for the next frame then.
With a frame limiter of Unlimited, or a limit at or above this rate, each frame is also drawn right away.
Only the patched build reads it."
  [keydelay]="Stable reads the keys and the cursor together, once per frame. So it judges a click where the cursor is slightly after the key press,
and a click slightly too early, while the cursor still moves to the circle, can hit. Lazer judges it where the cursor was at the press.

In stable, the delay is half a frame on average: 0.5 ms at 1000 fps, 0.25 ms at 2000 fps.

Caveats:
- It is the same as a slower keyboard: hits and hit sounds come later by the same time.
- A click slightly too late, when the cursor already leaves the circle, misses more easily.
- Mouse buttons are not delayed.
- Needs an osu-framework source with OSU_FRAMEWORK_KEY_DELAY; others ignore it."
  [pacing]="With it enabled, osu measures how long frames take to render,
and based on this, times each next frame to finish just before the compositor needs it.

Advantages:
- Virtually same or better latency as uncapped FPS: Shown frames are about as new as at a very high frame rate, while saving CPU and GPU.
- More even frames (on average); a simple test to tell the difference, is to circle the cursor very fast and check for any uneven spaces between cursor appearances.

Caveats:
- Works only on Wayland with OpenGL and without in-game VSync; other setups (e.g. X11 or Vulkan) draw as if it were off.
- Requires patched osu, so no pp or multiplayer.
- A frame can be late when the system wakes osu late for it: mostly when the CPU is busy, or with kernel preemption other than full.
  Then a slightly older frame shows instead (a whole refresh older with 1 frame per refresh). \`osu-perf doctor\` checks the settings for this.
  The patched osu asks for a short scheduler slice, which makes this rarer on Linux 6.12 or later; older kernels ignore it.
  Real-time priority would make it rarer too, but osu does not ask for it, so a realtime group or rtkit alone changes nothing."
  [slots]="Frame limiter for the frame pacer.

This sets a limit of FPS as a multiple of monitor Hz.
Increasing this number will increase maximum FPS limit the game will generate.
However, very important thing to understand, that you have to unlearn from both stable and lazer,
is that, with Frame Pacer enabled, generating FPS above monitor Hz does NOT impact your latency AT ALL.

The only thing more FPS will do is:
- Generate more CPU/GPU load and waste electricity;
- Reduce frame drops (if there are any at all).

So it's recommended to start with 1, and only increase if you're experiencing any frame drops or unevenness.
Raise it until they disappear.

Note on VRR:
If both your monitor and compositor support VRR, you should enable it, and then set this option to 1 and forget about it.
That's because the types of frame delays/drops that the values >1 intend to fix just don't happen with VRR on."
  [latecursor]="osu reads the mouse at the start of a game update, and draws the cursor later, on another thread.
With this on, it reads the mouse again just before it draws the cursor, and draws the cursor there.
The slower the updates and the drawing, the more it helps.

Only the picture of the cursor changes: hits, sliders and replays use the same positions as before.

Caveats:
- The cursor can be slightly ahead of its trail and of the rest of the frame.
- Only for a mouse: with osu's own tablet driver, or a tablet which the system reports as a pen, nothing changes.
- Needs osu and osu-framework sources with OSU_FRAMEWORK_LATE_CURSOR; others ignore it."
  [fresh]="Runs a game update right before each shown frame is drawn, so that the frame has the newest input.

Without it, updates run on their own timer, and a frame takes the newest one, which is up to one update old
(up to 1 ms at an update rate of 1000 Hz). That age also changes from frame to frame.

The cursor, the hit objects and the judgement all use the same update, so they stay in step.
It costs at most one more update per refresh. It helps less with a higher update rate.

To compare, look for \"update age\" in osu's performance log: it shows how old the updates of the shown frames were,
with this on and off. It needs osu's multi-threaded mode."
  [deadline]="Lets the frame pacer use the deadline which the compositor reports for each frame:
how long before the refresh a frame must be ready to be shown at it.

Without it, the pacer finds the deadline itself from frames which came too late, and each of those shows
a slightly older frame (a whole refresh older with 1 frame per refresh). With it, it needs no late frames
to find the deadline, or to follow it when the compositor changes it.

Only niri with the xx_presentation_deadline_v1 patch reports its deadline so far: an experimental protocol,
until the content_update_deadline event (wayland-protocols merge request 454) is part of Wayland.
Other compositors ignore it, and the pacer works as with it off."
  [framelog]="osu writes down when each frame was updated, drawn and shown, in ${ tilde "$FRAME_LOG"; }.
\"Launch with live view\" always turns it on. You need it here only to run \"osu-perf doctor --live\" yourself.
\`osu-perf doctor --live\` reads it while you play. With it off, the live panel cannot tell the parts of osu apart.

The file grows by about 100 MB per hour at 180 Hz. osu empties it at each start, so only the last session stays.
Needs an osu-framework source with OSU_FRAMEWORK_FRAME_LOG; others ignore it."
  [gamemode]="Its config tells which settings, for example the CPU governor.
Its renice and ioprio settings also apply to osu.

It is off by default, because gamemode's default config can pin osu to a few CPU cores.
\`osu-perf doctor\` shows the config, and which cores osu got."
  [prefix]="For example taskset -c 2-5, or env VAR=value.
osu's command goes after it as its arguments, as with %command% in Steam's launch options:

COMMAND gamemoderun alsaforce -- osu! ARGS (gamemoderun only with the Gamemode row on).

bash reads it, so quotes, \$VARIABLES and VAR=value before the command work.
The command must start osu itself, and stay until osu exits: the sound card goes back to PipeWire once it exits.
Ctrl+C and the signals of the launcher go to it, not to osu."
)

# SAVED: the values at the start, to show what changed since.
declare -A VAL=() ORIGIN=() FIXED=() SAVED=() SAVED_ORIGIN=()

# The regex comes first: shell arithmetic runs code hidden in other text.
check() {
  local v="$2"
  case "$1" in
    osu) [[ $v == source || $v == release || $v == path ]] ;;
    osu_src | fw_src) [[ $v == github || $v == locked || $v =~ ^branch:/.+@[^@]+$ || $v == tree:/* || $v =~ ^ref:[a-z][a-z0-9+]*:[^[:space:]]*[^[:space:].,]$ ]] ;;
    mesa) [[ $v == off || $v == on ]] ;;
    video) [[ $v == wayland || $v == x11 ]] ;;
    device) [ "$v" = skip ] || [ -n "${DEVICE_NAME[$v]+x}" ] ;;
    cardprofile) [[ $v == current || ($v == name:?* && $v != *$'\n'*) ]] ;;
    volume) [ "$v" = desktop ] || { [[ $v =~ ^[1-9][0-9]{0,2}$ ]] && [ "$v" -le 100 ]; } ;;
    pacing | latecursor | fresh | deadline | framelog | gamemode | mesa_trim | mesa_scanout) [[ $v =~ ^[01]$ ]] ;;
    slots) [[ $v =~ ^[1-8]$ ]] ;;
    keydelay) [[ $v =~ ^(0|0\.[0-9]?[1-9]|(1?[1-9]|10)(\.[0-9]?[1-9])?|20)$ ]] ;;
    prefix) [[ $v == none || ($v =~ ^cmd:.*[^[:space:]] && $v != *$'\n'*) ]] ;;
    *)
      [ "$v" = unset ] && return 0
      case "$1" in
        rate) [[ $v =~ ^[1-9][0-9]{3,5}$ ]] && [ "$v" -ge 8000 ] && [ "$v" -le 384000 ] ;;
        period) [[ $v =~ ^[1-9][0-9]{0,3}$ ]] && [ "$v" -ge 8 ] && [ "$v" -le 8192 ] ;;
        periods) [[ $v =~ ^[1-9][0-9]?$ ]] && [ "$v" -ge 2 ] && [ "$v" -le 16 ] ;;
        update) [[ $v =~ ^[1-9][0-9]{1,4}$ ]] && [ "$v" -ge 60 ] && [ "$v" -le 10000 ] ;;
        *) false ;;
      esac
      ;;
  esac
}

is_number() { [ -n "$1" ] && [ "$1" != unset ]; }
rate() { if visible rate && is_number "${VAL[rate]}"; then echo "${VAL[rate]}"; else echo "$DEFAULT_RATE"; fi; }
# The display protocol osu uses: wayland or x11.
video() { echo "${VAL[video]}"; }

# Whether the setting applies with the other picks.
visible() {
  case "$1" in
    osu_src | fw_src) [ "${VAL[osu]}" = source ] ;;
    mesa) [ "${ video; }" != x11 ] ;;
    mesa_trim | mesa_scanout) [ "${ video; }" != x11 ] && [ "${VAL[mesa]}" != off ] ;;
    volume | cardprofile) [ "${VAL[device]}" != skip ] ;;
    # Their variables also work without a device: alsaforce uses them for the one which osu opens.
    rate | period) [ "${VAL[device]}" != skip ] || lock "$1" >/dev/null ;;
    periods) visible period && is_number "${VAL[period]}" ;;
    # Settings of the patched osu-framework: only the patched build gets them.
    latecursor | update | keydelay) reads_framework_settings ;;
    pacing) reads_framework_settings && [ "${ video; }" != x11 ] ;;
    slots | fresh | deadline | framelog) reads_framework_settings && [ "${ video; }" != x11 ] && [ "${VAL[pacing]}" != 0 ] ;;
    gamemode) [ -z "${ no_gamemode; }" ] ;;
    *) true ;;
  esac
}

# Why a setting does not apply with the other picks, for its greyed-out row.
unused_because() {
  case "$1" in
    osu_src | fw_src) echo "only for the patched osu" ;;
    mesa) echo "only on Wayland" ;;
    mesa_trim | mesa_scanout)
      if [ "${ video; }" = x11 ]; then echo "only on Wayland"; else echo "only with a patched Mesa"; fi
      ;;
    volume | cardprofile | rate | period) echo "only with an ALSA device picked" ;;
    periods)
      if ! visible period; then unused_because period; else echo "only with a period size set"; fi
      ;;
    latecursor | update | keydelay) echo "only for the patched osu" ;;
    pacing)
      if ! reads_framework_settings; then echo "only for the patched osu"; else echo "only on Wayland"; fi
      ;;
    slots | fresh | deadline | framelog)
      if ! reads_framework_settings; then
        echo "only for the patched osu"
      elif [ "${ video; }" = x11 ]; then
        echo "only on Wayland"
      else
        echo "only with frame pacing on"
      fi
      ;;
    gamemode) no_gamemode ;;
  esac
}

# Why gamemoderun cannot start osu; empty if it can. The gamemoderun of the
# system must match the gamemoded which it runs, so the launcher has none.
no_gamemode() {
  if [[ ${LD_PRELOAD:-} == *libgamemodeauto* ]]; then
    echo "on already: the launcher runs under gamemoderun"
  elif ! command -v gamemoderun >/dev/null; then
    echo "needs gamemoderun in \$PATH (on NixOS: programs.gamemode.enable)"
  fi
}

# The flake input of a source row.
src_input() { if [ "$1" = osu_src ]; then echo osu-with-patches; else echo osu-framework-with-patches; fi; }

# The label of the GitHub sources, as flake refs: the branch, e.g.
# github:rszyma/osu/llm-perf-patches, or for the locked commit its short rev,
# e.g. github:rszyma/osu/1a2b3c4 (nix itself needs the full rev).
declare -A LOCKED_REV=()
src_label() {
  local input ref rev
  input="${ src_input "$1"; }"
  ref="${ original_ref "$input"; }" || ref="$input"
  [ "$2" = locked ] || {
    echo "$ref"
    return
  }
  if [ -z "${LOCKED_REV[$input]+x}" ]; then
    LOCKED_REV[$input]="$(jq -r --arg n "$input" '.nodes[$n].locked.rev // empty' "${SELF_FLAKE#path:}/flake.lock" 2>/dev/null)" || LOCKED_REV[$input]=""
  fi
  rev="${LOCKED_REV[$input]}"
  if [ -z "$rev" ]; then
    echo "$ref, locked"
  elif [[ $ref =~ ^(github:[^/]+/[^/]+) ]]; then
    echo "${BASH_REMATCH[1]}/${rev:0:7}"
  else
    echo "$ref?rev=${rev:0:7}"
  fi
}

# A warning, in yellow.
warn() { printf '\e[33m⚠ %s\e[0m' "$1"; }
# A good sign, with a green check.
good() { printf '\e[32m✔\e[0m %s' "$1"; }

# Why the setting cannot be changed; fails if it can.
lock() {
  if [ "${ORIGIN[$1]}" = env ]; then
    echo "set by ${ENV_VAR[$1]}"
  elif [ -n "${FIXED[$1]:-}" ]; then
    echo "${FIXED[$1]}"
  else
    return 1
  fi
}

# The values of a new profile.
declare -A DEFAULT=()
set_defaults() {
  local id
  for id in "${IDS[@]}"; do
    case "$id" in
      osu)
        DEFAULT[$id]="${OSU_PERF_LAUNCHER_DEFAULT_OSU:-path}"
        check osu "${DEFAULT[$id]}" || die "OSU_PERF_LAUNCHER_DEFAULT_OSU=${DEFAULT[$id]} is not path, release or source"
        ;;
      osu_src | fw_src) DEFAULT[$id]=locked ;;
      mesa) DEFAULT[$id]=off ;;
      mesa_trim | mesa_scanout) DEFAULT[$id]=1 ;;
      # Wayland in a Wayland session, also for the release, whose SDL would pick X11 on some
      # Wayland desktops.
      video) if [ -n "${WAYLAND_DISPLAY:-}" ]; then DEFAULT[$id]=wayland; else DEFAULT[$id]=x11; fi ;;
      device) DEFAULT[$id]=skip ;;
      # Unset, the patched osu-framework turns it on.
      pacing) if have_terminal; then DEFAULT[$id]=1; else DEFAULT[$id]=""; fi ;;
      # It writes about 100 MB per hour at 180 Hz.
      framelog) DEFAULT[$id]=0 ;;
      # Its default config can pin osu to a few cores (pin_cores).
      gamemode) DEFAULT[$id]=0 ;;
      period) DEFAULT[$id]=$CARD_PERIOD ;;
      # Most cards need at least 2.
      periods) DEFAULT[$id]=2 ;;
      # Not unset: osu-framework's own default draws as many as the frame limiter allows.
      slots) DEFAULT[$id]=1 ;;
      # It only adds latency, for the feel of stable.
      keydelay) DEFAULT[$id]=0 ;;
      # Compositors without the protocol ignore it: the pacer then works as with it off.
      deadline) DEFAULT[$id]=1 ;;
      # New, and not tried on enough computers yet.
      latecursor) DEFAULT[$id]=0 ;;
      fresh) DEFAULT[$id]=1 ;;
      prefix) DEFAULT[$id]=none ;;
      volume) DEFAULT[$id]=desktop ;;
      cardprofile) DEFAULT[$id]=current ;;
      *) DEFAULT[$id]="unset" ;;
    esac
  done
}

# Reads the variables and the remembered picks. With a terminal, settings
# without either get the value which their menu starts on; without one, they
# stay unset, and a missing audio device is an error, so that the launcher never
# falls back to the card the desktop plays on.
load() {
  local id v var
  for id in "${IDS[@]}"; do
    ORIGIN[$id]=default
    var="${ENV_VAR[$id]:-}"
    v="${var:+${!var:-}}"
    if [ -n "$v" ]; then
      [ "$id" != device ] || [ "$v" = skip ] || [[ $v == *,* ]] || v="$v,0"
      [ "$id" != prefix ] || v="cmd:$v"
      [ "$id" != framelog ] || v=1 # the variable is the path of the log
      if [ "$id" != device ] && ! check "$id" "$v"; then
        [ "$id" != video ] || die "$var=$v is not wayland or x11"
        [ "$id" != prefix ] || die "$var has no command"
        die "$var=$v is not a ${WHAT[$id]} in ${RANGE[$id]:-1|0}"
      fi
      VAL[$id]="$v" ORIGIN[$id]=env
      continue
    fi
    [ -r "${ settings_dir; }/${FILE[$id]}" ] || continue
    read -r v <"${ settings_dir; }/${FILE[$id]}" || true
    case "$id" in
      device) v="${v/ /,}" ;;                # "<card id> <device>" in the file
      # Their names in earlier versions.
      mesa) [[ $v != pinned && $v != system ]] || v=on ;;
      video) [ "$v" != unset ] || v=wayland ;;
      # Earlier versions left it to osu-framework, which drew as many as the frame limiter allowed.
      slots) [[ $v != unset && $v != default ]] || continue ;;
      *) [ "$v" != default ] || v="unset" ;;
    esac
    # A remembered card which is not plugged in stays: the menu shows it.
    if [ "$id" = device ] && [ -n "$v" ] || check "$id" "$v"; then
      VAL[$id]="$v" ORIGIN[$id]=remembered
    elif [ -n "$v" ]; then
      # Not for the note of a profile: it would move the menu.
      [ -n "${CHANGES_ONLY:-}" ] || info "ignoring the remembered ${WHAT[$id]} \"$v\": not valid"
    fi
  done

  set_defaults
  for id in "${IDS[@]}"; do
    [ "${ORIGIN[$id]}" = default ] || continue
    [ "$id" != device ] || have_terminal ||
      die "no remembered audio device: start osu-perf once from a terminal, or set OSU_PERF_LAUNCHER_CARD"
    VAL[$id]="${DEFAULT[$id]}"
  done
  if [ "${ORIGIN[period]}" = default ]; then
    if [ -n "${ALSAFORCE_BUFFER:-}" ]; then
      # Only the buffer was asked for, and it can be shorter than two of the default periods.
      VAL[period]="unset"
    else
      # About as long at a higher sample rate, as 128 frames at 192000 Hz are only 0.67 ms.
      for ((v = ${ rate; }; v * 2 > DEFAULT_RATE * 3; v /= 2)); do VAL[period]=$((VAL[period] * 2)); done
    fi
    DEFAULT[period]="${VAL[period]}"
  fi

  # Earlier versions kept a buffer size in frames: it becomes whole periods.
  local buffer=""
  if [ "${ORIGIN[periods]}" = default ] && is_number "${VAL[period]}" &&
    [ -r "${ settings_dir; }/buffer" ]; then
    read -r buffer <"${ settings_dir; }/buffer" || true
    if [[ $buffer =~ ^[1-9][0-9]{0,4}$ ]]; then
      v=$((buffer / VAL[period]))
      [ "$v" -ge 2 ] || v=2
      [ "$v" -le 16 ] || v=16
      VAL[periods]="$v" ORIGIN[periods]=remembered
    fi
  fi
  # ALSAFORCE_BUFFER fixes the buffer in frames, so the buffer row only shows it.
  if [ -n "${ALSAFORCE_BUFFER:-}" ]; then
    [[ $ALSAFORCE_BUFFER =~ ^[1-9][0-9]{1,4}$ ]] || die "ALSAFORCE_BUFFER=$ALSAFORCE_BUFFER is not a buffer size in frames"
    FIXED[periods]="set by ALSAFORCE_BUFFER=$ALSAFORCE_BUFFER frames"
  fi

}

# ms FRAMES RATE: prints the length in ms, e.g. "1.33 ms".
ms() {
  local cms=$((($1 * 100000 + $2 / 2) / $2)) # hundredths of a ms, rounded
  printf '%d.%02d ms' "$((cms / 100))" "$((cms % 100))"
}

# outputs_of DESC: "Headphones" for "Play HiFi quality Music (Headphones, Mic1, Mic2)", as ALSA's
# UCM names the profiles of a card. Other names stay.
outputs_of() {
  local parts=() part out=""
  if [[ $1 == *" ("*")" ]]; then
    part="${1##* \(}"
    IFS=, read -r -a parts <<<"${part%)}"
    for part in "${parts[@]}"; do
      part="${part# }"
      [[ ${part,,} == *mic* ]] || out+="${out:+, }$part"
    done
  fi
  echo "${out:-$1}"
}

# card_profile_name NAME: the outputs of the profile, or its whole name if another one has the same.
card_profile_name() {
  local desc="${PROFILE_DESC[$1]:-$1}" short other
  short="${ outputs_of "$desc"; }"
  for other in "${PROFILE_NAMES[@]}"; do
    if [ "$other" != "$1" ] && [ "${ outputs_of "${PROFILE_DESC[$other]}"; }" = "$short" ]; then short="$desc"; fi
  done
  echo "$short"
}

# How the screen shows value V: "on" and "off" for 1 and 0, short paths.
label() {
  case "$1:$2" in
    osu:source) echo "patched osu!" ;;
    osu:release) echo lazer-tracking ;;
    osu:path) echo "system osu!" ;;
    device:skip) echo "as set in osu" ;;
    cardprofile:name:*) card_profile_name "${2#name:}" ;;
    volume:desktop) echo "desktop volume" ;;
    volume:*) echo "$2%" ;;
    *_src:locked) echo bundled ;;
    *_src:github) echo newest ;;
    *_src:branch:*) echo "branch ${2##*@}" ;;
    *_src:tree:*) echo "local files" ;;
    *_src:ref:*) echo "${2#ref:}" ;;
    pacing:1 | latecursor:1 | fresh:1 | deadline:1 | framelog:1 | gamemode:1 | mesa_trim:1 | mesa_scanout:1) echo on ;;
    pacing:0 | latecursor:0 | fresh:0 | deadline:0 | framelog:0 | gamemode:0 | mesa_trim:0 | mesa_scanout:0) echo off ;;
    # Unset shows osu's own value, which it then uses.
    rate:unset) echo "$DEFAULT_RATE Hz" ;;
    period:unset) echo "$DEFAULT_PERIOD_MS ms" ;;
    update:unset) echo "$DEFAULT_UPDATE_RATE Hz" ;;
    video:wayland) echo Wayland ;;
    video:x11) echo X11 ;;
    prefix:none) echo none ;;
    prefix:cmd:*) echo "${2#cmd:}" ;;
    rate:* | update:*) echo "$2 Hz" ;;
    keydelay:0) echo off ;;
    keydelay:*) echo "$2 ms" ;;
    period:*) echo "${ ms "$2" "${ rate; }"; } ($2 frames)" ;;
    periods:*)
      local p="${VAL[period]}"
      is_number "$p" || p=$((${ rate; } * DEFAULT_PERIOD_MS / 1000))
      echo "${ ms $(($2 * p)) "${ rate; }"; } ($2 periods)"
      ;;
    *:) echo - ;;
    *) echo "$2" ;;
  esac
}

# src_from ID V: where the source V is, as a flake ref or the path of a clone.
src_from() {
  local v="${2#*:}"
  case "$2" in
    github | locked) src_label "$1" "$2" ;;
    branch:*) tilde "${v%@*}" ;;
    tree:*) tilde "$v" ;;
    ref:*) echo "$v" ;;
  esac
}

# about ID: what the setting is for, in the row of the screen. It stays the same whatever the
# value: the value column shows that, and the picker describes each choice.
about() {
  case "$1" in
    osu) echo "which osu! to run" ;;
    osu_src) echo "where the code of the patched osu comes from" ;;
    fw_src) echo "where the code of the patched osu-framework comes from" ;;
    mesa) echo "osu's own Mesa with the fixes below; the rest of the desktop keeps the system's Mesa" ;;
    mesa_trim) echo "apply patch to fix microstutters on AMD GPUs with direct scanout" ;;
    mesa_scanout) echo "apply patch to fix broken direct scanout on Wayland (specific to some Ryzen 7000/9000 iGPUs)" ;;
    video) echo "whether osu runs natively on Wayland, or on X11 through Xwayland" ;;
    device) echo "the sound card osu plays on directly, without PipeWire in between, for lower audio latency" ;;
    cardprofile) echo "which outputs of the card are on; the wrong one can mute osu" ;;
    volume) echo "how loud the card plays while osu runs" ;;
    rate) echo "higher rarely lowers audio latency, and on many cards only adds CPU load and crackles" ;;
    period) echo "smaller plays hit sounds sooner; too small can crackle" ;;
    periods) echo "fewer plays hit sounds sooner; too few can crackle" ;;
    update) echo "higher lowers input latency, for more CPU and GPU time" ;;
    keydelay) echo "mimics the timing of stable, which registers key presses slightly late; some players may prefer it" ;;
    pacing) echo "a better VSync: input latency comparable to 1000+ FPS, and even frames" ;;
    slots) echo "more give fewer frame drops, for more CPU and GPU time" ;;
    latecursor) echo "draws the cursor at the newest mouse position; experimental" ;;
    fresh) echo "lower and more even input latency, by up to one game update" ;;
    deadline) echo "fewer late frames, with a compositor that tells its deadline (so far only a patched niri)" ;;
    framelog) echo "only for \`osu-perf doctor --live\` in another terminal; Launch with live view has it on" ;;
    gamemode) echo "runs osu with gamemode, which applies its performance settings while osu runs" ;;
    prefix) echo "a command to start osu with, e.g. mangohud or taskset" ;;
  esac
}

# warning ID: a problem with the value of the setting, after its row; empty if none.
warning() {
  local plays=0
  case "$1:${VAL[$1]}" in
    osu:source) warn "unofficial: scores are not submitted, no pp" ;;
    osu:path)
      case "${ path_kind; }" in
        missing) warn "not found in \$PATH" ;;
        patched | unofficial) warn "unofficial: scores are not submitted, no pp" ;;
      esac
      ;;
    device:skip) ;;
    device:*)
      if [ -z "${DEVICE_NAME[${VAL[device]}]+x}" ]; then
        warn "not plugged in"
      elif [ "$CARD_USB_SPEED" = 12 ]; then
        warn "at USB 1 speed, sound comes about 1 ms later: try another USB port, without a hub"
      fi
      ;;
    cardprofile:name:*)
      # Without PipeWire, no profiles are known.
      if [ "${#PROFILE_NAMES[@]}" != 0 ]; then
        case "${PROFILE_AVAILABLE[${VAL[$1]#name:}]:-missing}" in
          missing) warn "this card has no such profile" ;;
          no) warn "nothing is plugged in for this profile" ;;
        esac
      fi
      ;;
    period:[0-9]*)
      # snd-usb-audio rounds shorter ones up, as the card gets one packet per ms.
      if [ "$CARD_USB_SPEED" = 12 ] && ((VAL[period] * 1000 < ${ rate; })); then
        warn "too short for USB 1 speed: the card uses 1 ms or more, at least $(((${ rate; } + 999) / 1000)) frames"
      fi
      ;;
    rate:unset) ;;
    rate:*)
      card_plays "${VAL[rate]}" || plays=$?
      [ "$plays" != 1 ] || warn "the card does not support this sample rate (it supports ${ card_rates_text; })"
      ;;
    deadline:1) deadline_support_text ;;
    keydelay:0) ;;
    keydelay:*) warn "adds latency on purpose, to mimic stable" ;;
    pacing:1)
      # osu-framework paces only with OpenGL and without vertical sync.
      case "$OSU_RENDERER" in
        Vulkan | Deferred_Vulkan) warn "doesn't work with Vulkan" ;;
        *) [[ $OSU_FRAME_SYNC != VSync* ]] || warn "doesn't work with in-game VSync" ;;
      esac
      ;;
  esac
}

# Reads the settings of osu! which turn off the frame pacing.
OSU_RENDERER="" OSU_FRAME_SYNC=""
read_osu_settings() {
  local key value
  OSU_RENDERER="" OSU_FRAME_SYNC=""
  [ -r "$FRAMEWORK_INI" ] || return 0
  while IFS=$' \t\r=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      Renderer) OSU_RENDERER="$value" ;;
      FrameSync) OSU_FRAME_SYNC="$value" ;;
    esac
  done <"$FRAMEWORK_INI"
  # These variables win over the setting.
  [ -z "${OSU_GRAPHICS_RENDERER:-}${OSU_GRAPHICS_SURFACE:-}" ] || OSU_RENDERER=""
}

# fact ID V: a few words about the choice V, next to it in the list. Empty if its name says it all.
fact() {
  local id="$1" v="$2" plays=0 out=""
  case "$id:$v" in
    osu:source) warn "scores are not submitted" ;;
    osu:release) echo "official, newest release" ;;
    osu:path)
      case "${ path_kind; }" in
        missing) warn "not found in \$PATH" ;;
        official) echo official ;;
        unknown) echo "a build of unknown origin" ;;
        *) warn "scores are not submitted" ;;
      esac
      ;;
    *_src:"<branch>") echo "of a git clone on this computer" ;;
    *_src:"<tree>") echo "of a git clone on this computer, with uncommitted changes" ;;
    *_src:"<ref>") echo "for example github:owner/repo/branch" ;;
    *_src:ref:*) ;;
    *_src:*) src_from "$id" "$v" ;;
    prefix:"<cmd>") echo "for example mangohud" ;;
    device:skip) ;;
    device:*) if [ -n "${DEVICE_NAME[$v]+x}" ]; then echo "${DEVICE_NAME[$v]}"; else warn "not plugged in"; fi ;;
    cardprofile:current) [ -z "$PROFILE_NOW" ] || echo "now: ${ card_profile_name "$PROFILE_NOW"; }" ;;
    cardprofile:*)
      case "${PROFILE_AVAILABLE[${v#name:}]:-missing}" in
        missing) warn "this card has no such profile" ;;
        no) warn "nothing is plugged in for this profile" ;;
        *) [ "${v#name:}" != "$PROFILE_NOW" ] || echo "on now" ;;
      esac
      ;;
    volume:desktop) echo "as before osu starts" ;;
    volume:*) echo "${ volume_db "$v"; } dB" ;;
    rate:*)
      [ "$v" != unset ] || v="$DEFAULT_RATE" out="osu default"
      card_plays "$v" || plays=$?
      case "$plays" in
        0) echo "${out:+$out · }${ good supported; }" ;;
        1) echo "${out:+$out · }${ warn "not supported by the card"; }" ;;
        *) echo "$out" ;;
      esac
      ;;
    period:unset) echo "osu default" ;;
    period:*) echo "$v frames" ;;
    periods:*) echo "$v periods" ;;
    # Input arrives at a random time, so it waits half a frame on average for the next one.
    update:unset) echo "${ fact update "$DEFAULT_UPDATE_RATE"; } · osu default" ;;
    update:*) echo "input waits ${ ms 1 $((v * 2)); } on average" ;;
    slots:1) echo "recommended" ;;
    slots:*) echo "up to $v× the monitor's Hz" ;;
    keydelay:0) echo "lowest latency" ;;
    keydelay:0.25) echo "mimics stable at about 2000 fps" ;;
    keydelay:0.5) echo "mimics stable at about 1000 fps" ;;
  esac
}

# describe ID V: what else to know about the choice V, below the list. Empty if there is nothing.
describe() {
  local id="$1" v="$2" src
  [ "$v" != "<typed>" ] || return 0
  case "$id:$v" in
    osu:source)
      echo "osu! and osu-framework with the latency patches, built on this computer from the two sources below. That takes 1-2 minutes after a change."
      ;;
    osu:release)
      src="${ original_ref lazer-tracking; }" || src="the lazer-tracking flake on GitHub"
      if [[ "$src" =~ ^github:([^/]+/[^/?]+) ]]; then src="https://github.com/${BASH_REMATCH[1]}"; fi
      echo "ppy's official build, packaged in $src. It is the newest release, and scores are submitted."
      echo
      echo "It does not have the latency patches, so frame pacing, the update rate and the key delay do not apply."
      ;;
    osu:path)
      if [ "${ path_kind; }" = missing ]; then
        echo "The osu! which is installed on this computer. None was found in \$PATH."
      else
        echo "The osu! which is installed on this computer, without a build: ${ path_osu; }"
      fi
      ;;
    *_src:locked) echo "The version which comes with this launcher. It changes when the launcher is updated." ;;
    *_src:github) echo "The newest commit of the branch on GitHub. It may be untested, and can need a build at each start." ;;
    *_src:branch:* | *_src:"<branch>") echo "A branch of a git clone on this computer. Only what is committed gets built." ;;
    *_src:tree:* | *_src:"<tree>") echo "The files of a git clone on this computer, with uncommitted changes. Files which git does not track are left out." ;;
    *_src:ref:* | *_src:"<ref>") echo "Any other place which nix can fetch from." ;;
    device:skip) echo "osu's output device setting stays as it is." ;;
    cardprofile:name:*)
      # pavucontrol and pwvucontrol show the whole name.
      [ "${ card_profile_name "${v#name:}"; }" = "${PROFILE_DESC[${v#name:}]:-${v#name:}}" ] || echo "Its whole name: ${PROFILE_DESC[${v#name:}]}"
      ;;
    volume:desktop) echo "The card keeps the volume which the desktop had before osu starts." ;;
    volume:*) echo "As loud as $v% on the desktop." ;;
    rate:*)
      [ "$v" != unset ] || v="$DEFAULT_RATE"
      card_plays "$v" || [ $? = 2 ] || echo "The card supports ${ card_rates_text; }."
      ;;
    slots:[2-9]) echo "Only useful if frames drop." ;;
    prefix:cmd:*) echo "Starts osu as: ${v#cmd:} … osu!" ;;
  esac
}

# help ID: the long explanation of a setting. Where the choices have nothing in common, it is the one
# of the current choice.
help() {
  case "$1" in
    osu | *_src) describe "$1" "${VAL[$1]}" ;;
    *) echo "${HELP[$1]}" ;;
  esac
}

# rank ID V: a number which is higher for better values.
rank() {
  case "$1" in
    # Shorter is better: minus the length in µs at the picked sample rate.
    period) echo "$((-$2 * 1000000 / ${ rate; }))" ;;
    *) echo "$2" ;;
  esac
}

# choices ID: one "<key>" per line, best first. For numbers: "unset" (osu's
# own value), the usual values better than it, and the current value. Keys in
# <> ask for more on the screen.
choices() {
  local id="$1" default values=() v r default_rank current
  case "$id" in
    osu) printf "%s\n" path release source ;;
    osu_src | fw_src)
      printf '%s\n' locked github
      [[ ${VAL[$id]} != branch:* && ${VAL[$id]} != tree:* && ${VAL[$id]} != ref:* ]] || echo "${VAL[$id]}"
      printf '%s\n' "<branch>" "<tree>" "<ref>"
      ;;
    mesa) printf '%s\n' off on ;;
    video) printf '%s\n' wayland x11 ;;
    device)
      printf '%s\n' skip "${DEVICE_KEYS[@]}"
      check device "${VAL[device]}" || echo "${VAL[device]}"
      ;;
    pacing | latecursor | fresh | deadline | framelog | gamemode | mesa_trim | mesa_scanout) printf '%s\n' 1 0 ;;
    cardprofile)
      echo current
      for v in "${PROFILE_NAMES[@]}"; do echo "name:$v"; done
      [ "${VAL[$id]}" = current ] || [ -n "${PROFILE_AVAILABLE[${VAL[$id]#name:}]+x}" ] || echo "${VAL[$id]}"
      ;;
    volume)
      echo desktop
      { printf '%s\n' 10 20 30 40 50 60 70 80 90 100; [ "${VAL[volume]}" = desktop ] || echo "${VAL[volume]}"; } | sort -n -u
      ;;
    prefix)
      echo none
      [ "${VAL[prefix]}" = none ] || echo "${VAL[prefix]}"
      echo "<cmd>"
      ;;
  esac
  case "$id" in
    rate) default=$DEFAULT_RATE values=(192000 96000 48000) ;;
    period) default=$((${ rate; } * DEFAULT_PERIOD_MS / 1000)) values=(8 16 32 64 128 256 512 1024) ;;
    periods)
      printf '%s\n' 2 3 4 "${VAL[periods]}" | sort -n -u
      return
      ;;
    update) default=$DEFAULT_UPDATE_RATE values=(2000 1500) ;;
    slots)
      printf '%s\n' 1 2 3 4 5 6 7 8
      return
      ;;
    keydelay)
      printf '%s\n' 0 0.25 0.5 "${VAL[keydelay]}" | LC_ALL=C sort -n -u
      return
      ;;
    *) return 0 ;;
  esac
  current="${VAL[$id]/#unset/}"
  default_rank="${ rank "$id" "$default"; }"
  for v in "${values[@]}" "$default" "$current"; do
    if [ -z "$v" ] || ! check "$id" "$v"; then continue; fi
    r="${ rank "$id" "$v"; }"
    [ "$v" = "$default" ] || [ "$v" = "$current" ] || [ "$r" -gt "$default_rank" ] || continue
    echo "$v"
  done | sort -n -u | while read -r v; do
    if [ "$v" = "$default" ]; then echo unset; else echo "$v"; fi
  done
}

# Picks which keep the launch from going ahead.
problems() {
  local key="${VAL[device]}" id path plays=0
  if [ "$key" != skip ] && [ -z "${DEVICE_NAME[$key]+x}" ]; then
    echo "no playback device $key (see aplay -l); pick another one"
  fi
  if is_number "${VAL[rate]}"; then
    # 2 is unknown, for example while another program plays on the card.
    card_plays "${VAL[rate]}" || plays=$?
    [ "$plays" != 1 ] || echo "${DEVICE_NAME[$key]} does not play ${VAL[rate]} Hz (it plays ${ card_rates_text; }); pick another rate"
  fi
  if [ "${VAL[osu]}" = path ] && ! path_osu >/dev/null; then
    echo "no osu! in \$PATH; pick another osu"
  fi
  for id in osu_src fw_src; do
    visible "$id" || continue
    path="${ clone_path "${VAL[$id]}"; }" || continue
    [ -d "$path" ] || echo "${TITLE[$id]}: ${ tilde "$path"; } does not exist"
  done
}

# Writes the picks which differ from the remembered ones. Untouched defaults
# stay unwritten, except the device, which a launch without a terminal needs.
remember() {
  local id v old
  for id in "${IDS[@]}"; do
    v="${VAL[$id]}"
    visible "$id" && ! lock "$id" >/dev/null && [ -n "$v" ] || continue
    [ "${ORIGIN[$id]}" != default ] || [ "$id" = device ] || continue
    [ "$id" != device ] || v="${v/,/ }"
    old=""
    if [ -r "$(settings_dir)/${FILE[$id]}" ]; then read -r old <"$(settings_dir)/${FILE[$id]}" || true; fi
    [ "$v" != "$old" ] || continue
    mkdir -p "$(settings_dir)"
    printf "%s\n" "$v" >"$(settings_dir)/${FILE[$id]}"
  done
}

# The local path in a source value; fails for other values.
clone_path() {
  case "$1" in
    tree:*) echo "${1#tree:}" ;;
    branch:*)
      local v="${1#branch:}"
      echo "${v%@*}"
      ;;
    *) return 1 ;;
  esac
}

# --- the screen ---------------------------------------------------------------

# --- profiles ---------------------------------------------------------------

# Each profile keeps its own picks in $PROFILES/<name>, like the profiles of a
# browser. The clone paths typed in, the GC roots and the build log are shared.
PROFILES="$STATE/profiles"
PROFILE_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$'

# The directory of the picks of the profile in use.
settings_dir() { echo "$PROFILES/$PROFILE"; }

# The profiles, by name.
list_profiles() {
  local d
  for d in "$PROFILES"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    echo "${d##*/}"
  done
}

# Picks PROFILE: the --profile one, else the one launched last, else
# "default". Moves the picks of versions without profiles to "default".
init_profiles() {
  local id moved=0
  if [ ! -d "$PROFILES" ]; then
    mkdir -p "$PROFILES/default"
    for id in "${IDS[@]}"; do
      [ -e "$STATE/${FILE[$id]}" ] || continue
      mv "$STATE/${FILE[$id]}" "$PROFILES/default/"
      moved=1
    done
    [ "$moved" = 0 ] || info "moved the remembered picks to the profile \"default\""
  fi
  if [ -n "$PROFILE_ARG" ]; then
    [[ $PROFILE_ARG =~ $PROFILE_RE ]] ||
      die "\"$PROFILE_ARG\" is not a profile name: letters, digits, \".\", \"_\" and \"-\", up to 40"
    PROFILE="$PROFILE_ARG"
  else
    PROFILE=""
    if [ -r "$STATE/last-profile" ]; then read -r PROFILE <"$STATE/last-profile" || true; fi
    [[ $PROFILE =~ $PROFILE_RE ]] && [ -d "$PROFILES/$PROFILE" ] || PROFILE=default
  fi
  if [ ! -d "$PROFILES/$PROFILE" ]; then
    mkdir -p "$PROFILES/$PROFILE"
    info "new profile \"$PROFILE\": it starts with the defaults"
  fi
}

# Loads the picks of PROFILE, and keeps them in SAVED to show changes.
load_profile() {
  local id
  load
  for id in "${IDS[@]}"; do SAVED[$id]="${VAL[$id]}" SAVED_ORIGIN[$id]="${ORIGIN[$id]}"; done
}

# Whether a pick differs from the remembered one.
has_changes() {
  local id
  for id in "${IDS[@]}"; do [ "${VAL[$id]}" = "${SAVED[$id]:-}" ] || return 0; done
  return 1
}

# Deletes profile NAME: only the files of its picks, so a directory with other
# files stays (and says so).
delete_profile() {
  local dir="$PROFILES/$1" id
  for id in "${IDS[@]}"; do rm -f "$dir/${FILE[$id]}"; done
  rm -f "$dir/.last-used" # of earlier versions
  rmdir "$dir" 2>/dev/null || {
    STATUS="${ tilde "$dir";} has other files: delete it by hand"
    return 1
  }
  STATUS="deleted the profile \"$1\""
}

# Makes the next start without --profile open this one, unless --profile picked it: like Firefox -P,
# the flag is for this start only.
remember_profile() {
  if [ -z "$PROFILE_ARG" ] || [ "$PROFILE_PICKED" = 1 ]; then
    printf "%s\n" "$PROFILE" >"$STATE/last-profile"
  fi
}

# Switches to profile NAME. Asks first if picks have changed, as only Launch and Ctrl+S save them.
switch_profile() {
  if has_changes &&
    ! gum confirm "Drop the changes of the profile \"$PROFILE\"?" --default=false; then
    return 1
  fi
  PROFILE="$1" PROFILE_PICKED=1
  load_profile
  remember_profile
}

# Reads one key press -> KEY: up, down, left, right, home, end, pgup, pgdn,
# enter, esc, del, quit, save, or the character; or "timeout" after TIMEOUT seconds, if given.
NEXT_KEY=""
read_key() {
  local k a="" b="" status=0
  if [ -n "$NEXT_KEY" ]; then
    KEY="$NEXT_KEY" NEXT_KEY=""
    return
  fi
  if [ -n "${1:-}" ]; then IFS= read -rsn1 -t "$1" k || status=$?; else IFS= read -rsn1 k || status=$?; fi
  if [ "$status" -gt 128 ]; then
    KEY=timeout
    return
  elif [ "$status" != 0 ]; then
    # The terminal is gone.
    KEY=quit
    return
  fi
  case "$k" in
    $'\x11') KEY=quit ;;
    $'\x13') KEY=save ;;
    "") KEY=enter ;;
    $'\e')
      IFS= read -rsn1 -t 0.05 a || true
      [ -z "$a" ] || IFS= read -rsn1 -t 0.05 b || true
      case "$a$b" in
        "") KEY=esc ;;
        "[A" | OA) KEY=up ;;
        "[B" | OB) KEY=down ;;
        "[C" | OC) KEY=right ;;
        "[D" | OD) KEY=left ;;
        "[H" | OH) KEY=home ;;
        "[F" | OF) KEY=end ;;
        "[3" | "[5" | "[6")
          IFS= read -rsn1 -t 0.05 k || true
          case "$b" in 3) KEY=del ;; 5) KEY=pgup ;; 6) KEY=pgdn ;; esac
          ;;
        *) KEY="" ;;
      esac
      ;;
    *) KEY="$k" ;;
  esac
}

# For explanations in the rows of a menu.
GRAY=$'\e[38;5;247m'
# The mark of a choice which asks for a value, in place of the radio button.
ASKS="$GRAY·"$'\e[0m '

# value_color ID V: blue for what differs from a new profile. The default has the color of the text.
# Not gray: that is for what is not used.
value_color() {
  if [ "$2" = "${DEFAULT[$1]}" ]; then printf '\e[0m'; else printf '\e[38;5;117m'; fi
}

MENU_LINES=0
MENU_TYPE="" # digits or name: menu returns for such keys and Backspace, with the KEY
TTY_STATE="" # the settings of the terminal before the menu

# Clears the menu on the terminal, for other output.
menu_erase() {
  [ "$MENU_LINES" = 0 ] || printf '\e[%sF\e[J' "$MENU_LINES" >&2
  MENU_LINES=0
  printf '\e[?7h\e[?25h' >&2
}

# gum prompts and spinners draw from the cursor down: clear the menu first.
gum() {
  [ "$MENU_LINES" = 0 ] || menu_erase
  command gum "$@"
}

# A list on the terminal, like gum choose, which also tells left, right and
# Del apart (gum has no such keys).
# menu HINT HEADER AT LABEL KEY [LABEL KEY]... -> PICKED (the key of the row)
# and ACTION (enter, left, right, del, undo, rename, or type with MENU_TYPE set; or refresh, when the function MENU_POLL,
# called while no key is pressed, succeeds). The cursor starts on the row with
# key AT; rows with the key "section" are headings. Fails on Esc and Ctrl+Q, with
# ACTION esc or quit.
MENU_POLL=""
# wrap TEXT WIDTH -> WRAPPED: the lines of TEXT, wrapped at words. The lines of a paragraph are
# joined first. Warnings and list items ("- ") start a new line.
wrap() {
  local line word out="" indent="" plain width="$2" words length=0
  WRAPPED=()
  # For the color codes, which have no width. Only here: it changes what "*(" means in other patterns.
  shopt -s extglob
  while IFS= read -r line; do
    plain="${line//$'\e['*([0-9;])m/}"
    if [ -z "$plain" ] || [[ $plain == "- "* || $plain == "⚠"* || $plain == "● "* || $out == *$'\e[0m' ]]; then
      [ -z "$out" ] || WRAPPED+=("$out")
      out="" indent=""
      [ -n "$plain" ] || WRAPPED+=("$line")
      [[ $plain != "- "* ]] || indent="  "
    fi
    read -ra words <<<"$line"
    for word in "${words[@]}"; do
      plain="$word"
      [[ $word != *$'\e'* ]] || plain="${word//$'\e['*([0-9;])m/}"
      if [ -z "$out" ]; then
        out="$word" length="${#plain}"
      elif ((length + 1 + ${#plain} > width)); then
        WRAPPED+=("$out")
        out="$indent$word" length=$((${#indent} + ${#plain}))
      else
        out+=" $word" length=$((length + 1 + ${#plain}))
      fi
    done
  done <<<"$1"
  [ -z "$out" ] || WRAPPED+=("$out")
  shopt -u extglob
}

# What to know about a row, by its key: shows below the list while the cursor is on it.
declare -A MENU_ABOUT=()
menu() {
  local hint="$1" header="$2" at="$3" labels=() keys=() hl=() i n cur=0 low top=0 rows height
  local cols out lines step label lead about=() space
  local first_column=$'^((\e\\[[0-9;]*m|│| )*)([^ ]*( [^ ]+)*)(.*)$'
  shift 3
  while [ "$#" -ge 2 ]; do
    labels+=("$1") keys+=("$2")
    shift 2
  done
  n="${#keys[@]}"
  for i in "${!keys[@]}"; do [ "${keys[i]}" != "$at" ] || cur="$i"; done
  mapfile -t hl <<<"$header"
  read -r rows cols < <(stty size 2>/dev/null || echo "24 80")
  height=$((rows - ${#hl[@]} - 2))
  # At least two lines, between empty ones, stay for the text about the row.
  [ "${#MENU_ABOUT[@]}" = 0 ] || height=$((height - 4))
  [ "$height" -ge 3 ] || height=3
  # Long lines are cut, not wrapped, so each row takes one line.
  printf '\e[?25l\e[?7l' >&2
  # A menu draws over the one before it, which stays until then.
  lines="$MENU_LINES" step=1
  while :; do
    while [ "${keys[cur]}" = section ]; do cur=$(((cur + step + n) % n)); done
    [ "$cur" -ge "$top" ] || top="$cur"
    # Two rows after the cursor stay in view.
    low=$((cur + 2))
    [ "$low" -lt "$n" ] || low=$((n - 1))
    [ "$height" -ge 8 ] || low="$cur"
    [ "$low" -lt $((top + height)) ] || top=$((low - height + 1))
    # A heading above the first row shows when the list is at its top.
    [ "$top" != 1 ] || [ "${keys[0]}" != section ] || top=0
    # One frame, drawn over the old one in one go (synchronized output), so it does not flicker.
    out=$'\e[?2026h'
    [ "$lines" = 0 ] || out+=$'\e['"$lines"F
    lines=0
    for i in "${hl[@]}"; do
      out+=$'\e[2K\e[38;5;99m'"$i"$'\e[0m\n'
      lines=$((lines + 1))
    done
    for ((i = top; i < n && i < top + height; i++)); do
      if [ "$i" = "$cur" ]; then
        label="${labels[i]}"
        # Only the first column gets the highlight. Two spaces end it.
        [[ $label =~ $first_column ]]
        step="${BASH_REMATCH[3]}" lead="${BASH_REMATCH[1]%"$GRAY"}" out+=$'\e[2K'
        # In a list far to the right, the mark is next to the choice.
        if [[ $lead == *"      " ]]; then
          out+="  ${lead%  }"$'\e[38;5;212m› '
        else
          out+=$'\e[38;5;212m›\e[0m '"$lead"
        fi
        out+=$'\e[38;5;212m'"${step//$'\e[0m'/$'\e[0m\e[38;5;212m'}"$'\e[0m'
        # A row which is not used stays dim.
        [[ $label != $'\e[2m'* ]] || out+=$'\e[2m'
        out+="${BASH_REMATCH[5]}"$'\e[0m\n'
      else
        out+=$'\e[2K  '"${labels[i]}"$'\n'
      fi
      lines=$((lines + 1))
    done
    if [ -n "${MENU_ABOUT[${keys[cur]}]:-}" ]; then
      wrap "${MENU_ABOUT[${keys[cur]}]}" "$((cols > 104 ? 100 : cols - 4))"
      about=("${WRAPPED[@]}")
      space=$((rows - lines - 4))
      if [ "${#about[@]}" -gt "$space" ]; then
        about=("${about[@]:0:space-1}" $'\e[0m\e[2m… a taller window shows the rest')
      fi
      out+=$'\e[2K\n'
      for i in "${about[@]}"; do out+=$'\e[2K  '"$i"$'\n'; done
      out+=$'\e[0m'
      lines=$((lines + 1 + ${#about[@]}))
    fi
    [ "${#MENU_ABOUT[@]}" = 0 ] || out+=$'\e[2K\n' lines=$((lines + 1))
    out+=$'\e[2K\e[2m'"$hint"$'\e[0m\n\e[J\e[?2026l'
    lines=$((lines + 1))
    MENU_LINES="$lines"
    printf "%s" "$out" >&2

    if [ -n "$MENU_POLL" ]; then read_key 0.2; else read_key; fi
    while [ "$KEY" = timeout ]; do
      if "$MENU_POLL"; then
        PICKED="${keys[cur]}" ACTION=refresh
        return 0
      fi
      read_key 0.2
    done
    case "$MENU_TYPE:$KEY" in
      digits:[0-9] | name:[A-Za-z0-9._-] | [dn]*:$'\x7f' | [dn]*:$'\b')
        PICKED="${keys[cur]}" ACTION="type"
        return 0
        ;;
    esac
    case "$KEY" in
      up | k) cur=$(((cur - 1 + n) % n)) step=-1 ;;
      down | j) cur=$(((cur + 1) % n)) step=1 ;;
      home | pgup) cur=0 step=1 ;;
      end | pgdn) cur=$((n - 1)) step=-1 ;;
      enter | left | right | del | h | l | esc | quit | save | u | r)
        case "$KEY" in h) KEY=left ;; l) KEY=right ;; u) KEY=undo ;; r) KEY=rename ;; esac
        PICKED="${keys[cur]}" ACTION="$KEY"
        [ "$KEY" != esc ] && [ "$KEY" != quit ] || return 1
        return 0
        ;;
    esac
  done
}

STATUS=""
LIVE_VIEW="" # set when the live view shows here while osu runs

# What the typed name is for: <new>, <copy>, a profile to rename, or nothing.
NAMING=""

# profile_note NAME: what differs from a new profile, in the words of the closed groups.
profile_note() {
  local CHANGES_ONLY=1 page text out=""
  if [ "$1" != "$PROFILE" ]; then
    # load and summary use these instead of the ones of the profile in use.
    local PROFILE="$1"
    local -A VAL=() ORIGIN=()
    load
  fi
  for page in "${PAGES[@]}"; do
    text="${ summary "$page"; }"
    out+="${text:+${out:+ · }$text}"
  done
  echo "$out"
}
declare -A PROFILE_NOTES=() # while the list is open

# note_profiles NAME...: fills PROFILE_NOTES. What all profiles have in common is left out, as it
# does not tell them apart.
note_profiles() {
  local name part note rest
  local -A count=()
  for name in "$@"; do
    note="${ profile_note "$name"; }"
    PROFILE_NOTES[$name]="$note"
    rest="${note:+$note · }"
    while [ -n "$rest" ]; do
      part="${rest%% · *}" rest="${rest#* · }"
      count[$part]=$((${count[$part]:-0} + 1))
    done
  done
  for name in "$@"; do
    note="" rest="${PROFILE_NOTES[$name]:+${PROFILE_NOTES[$name]} · }"
    while [ -n "$rest" ]; do
      part="${rest%% · *}" rest="${rest#* · }"
      [ "${count[$part]}" = "$#" ] || note+="${note:+ · }$part"
    done
    PROFILE_NOTES[$name]="$note"
  done
}

# Adds the profiles to the args of main_menu, below the row of the profile.
profile_rows() {
  local name mark pad i keys=() names=() notes=() marks=() width=0 profiles=()
  pad="${ printf "%24s" "";}"
  mapfile -t profiles < <(list_profiles)
  for name in "${profiles[@]}"; do
    # Not for each frame. A renamed profile has none yet.
    [ -n "${PROFILE_NOTES[$name]+x}" ] || note_profiles "${profiles[@]}"
    mark="$GRAY○"$'\e[0m '
    [ "$name" != "$PROFILE" ] || mark="◉ "
    keys+=("$name") names+=("$name") notes+=("${PROFILE_NOTES[$name]}") marks+=("$mark")
    MENU_ABOUT["choice:$name"]="Enter switches to it, r renames it, Del deletes it."
  done
  MENU_ABOUT["choice:$PROFILE"]="The profile in use. r renames it."
  keys+=("<new>" "<copy>") names+=("new…" "copy…") marks+=("$ASKS" "$ASKS")
  notes+=("starts with the defaults" "starts with the settings of \"$PROFILE\", as shown")
  # The notes stay in one column while a name is typed.
  for i in "${!keys[@]}"; do
    [ "${keys[i]}" = "$NAMING" ] || [ "${#names[i]}" -lt "$width" ] || width="${#names[i]}"
  done
  [ "$width" -ge 12 ] || width=12
  [ "${#TYPED}" -lt "$width" ] || [ -z "$NAMING" ] || width=$((${#TYPED} + 1))
  for i in "${!keys[@]}"; do
    [ "${keys[i]}" != "$NAMING" ] || names[i]="$TYPED▏"
    name="${names[i]}"
    # Padded by characters: printf pads by bytes.
    [ -z "${notes[i]}" ] || name+="${ printf "%*s" "$((width - ${#name}))" ""; }  $GRAY${notes[i]}"$'\e[0m'
    args+=("$pad${marks[i]}$name" "choice:${keys[i]}")
  done
}

# Enter on NAME in the list: switches to the profile, or makes a new one with the typed name.
# Fails if the list stays open.
pick_profile() {
  local name="$1"
  case "$name" in
    "$NAMING" | "<"*) ;;
    "$PROFILE") return 0 ;;
    *)
      switch_profile "$name"
      return
      ;;
  esac
  if [ "$NAMING" != "$name" ]; then
    NAMING="$name" TYPED=""
    return 1
  elif [ "$TYPED" = "$name" ]; then
    NAMING=""
    return 1
  elif ! [[ $TYPED =~ $PROFILE_RE ]]; then
    STATUS="a name starts with a letter or a digit, then also . _ -"
    return 1
  elif [ -e "$PROFILES/$TYPED" ]; then
    STATUS="there is a profile \"$TYPED\" already"
    return 1
  fi
  if [ "$name" = "<new>" ]; then
    mkdir -p "$PROFILES/$TYPED"
    switch_profile "$TYPED" || {
      rmdir "$PROFILES/$TYPED"
      return 1
    }
  elif [ "$name" != "<copy>" ]; then
    mv -T -- "$PROFILES/$name" "$PROFILES/$TYPED" || {
      STATUS="can not rename the profile \"$name\""
      return 1
    }
    # The next start uses the profile of the last launch, which can be another one with --profile.
    if [ "$(cat "$STATE/last-profile" 2>/dev/null)" = "$name" ]; then
      printf "%s\n" "$TYPED" >"$STATE/last-profile"
    fi
    # The changes on the screen stay.
    if [ "$name" = "$PROFILE" ]; then
      PROFILE="$TYPED" PROFILE_PICKED=1
      remember_profile
    fi
    STATUS="renamed the profile \"$name\" to \"$TYPED\""
    # The list stays open, on the new name.
    NAMING="" at="choice:$TYPED"
    return 1
  else
    # The picks as the screen shows them, the changed ones too.
    PROFILE="$TYPED" PROFILE_PICKED=1
    mkdir -p "$PROFILES/$PROFILE"
    remember
    load_profile
    remember_profile
  fi
  NAMING=""
}

# Switches to the profile before or after this one: cycle_profile left|right.
cycle_profile() {
  local names=() i cur=0 step=1
  mapfile -t names < <(list_profiles)
  if [ "${#names[@]}" -lt 2 ]; then
    STATUS="there is only one profile: Enter makes more"
    return
  fi
  [ "$1" = right ] || step=-1
  for i in "${!names[@]}"; do [ "${names[i]}" != "$PROFILE" ] || cur="$i"; done
  switch_profile "${names[(cur + step + ${#names[@]}) % ${#names[@]}]}" || true
}

# choose HEADER AT LABEL KEY [LABEL KEY]... -> PICKED (a KEY).
# Fails on Esc. The cursor starts on the item with the key AT.
choose() {
  local header="$1" at="$2"
  shift 2
  while menu "↑↓ move • enter pick • esc back" "$header" "$at" "$@"; do
    [ "$ACTION" != enter ] || return 0
    at="$PICKED"
  done
  return 1
}

# The name of the choice V of ID in the list.
choice_name() {
  local name
  case "$1:$2" in
    *_src:"<branch>") echo "local branch…" ;;
    *_src:"<tree>") echo "local files…" ;;
    *_src:"<ref>") echo "flake ref…" ;;
    prefix:"<cmd>") echo "command…" ;;
    *:"<typed>") echo "${TYPED:-other}${TYPED:+▏}" ;;
    period:[0-9]* | periods:*)
      # The number of frames or periods is in the next column.
      name="${ label "$1" "$2"; }"
      echo "${name% (*}"
      ;;
    *) label "$1" "$2" ;;
  esac
}

# Lines "<name>  <fact>", names padded to one width: lines_for ID KEY... -> LINES_OUT.
lines_for() {
  local id="$1" k width=0 est mark text names=() i=0 ESTIMATE_PART
  ESTIMATE_PART="${ part_of "$1"; }"
  shift
  for k in "$@"; do
    names+=("${ choice_name "$id" "$k"; }")
    [ "${#names[-1]}" -le "$width" ] || width="${#names[-1]}"
  done
  LINES_OUT=()
  for k in "$@"; do
    # Radio buttons: the current value is the filled one.
    mark="$GRAY○"$'\e[0m '
    [ "$k" != "${VAL[$id]}" ] || mark="◉ "
    [[ $k != "<"* ]] || mark="$ASKS"
    if [ "$k" = "<typed>" ]; then text="type a number, ${RANGE[$id]/../ to }"; else text="${ fact "$id" "$k"; }"; fi
    if [[ $ESTIMATED_IDS == *" $id "* ]] && [ "$id:$k" != osu:path ]; then
      est=""
      if estimate_running "$id" "$k"; then
        est="checking…"
      elif est="${ estimate_of "$id" "$k"; }"; then
        est="${ pretty_estimate "$est"; }"
      fi
      [ -z "$est" ] || text+="${text:+$GRAY · }$est"
    fi
    # Padded by characters: printf pads by bytes.
    LINES_OUT+=("$mark${names[i]}${ printf "%*s" "$((width - ${#names[i]}))" ""; }  $GRAY$text"$'\e[0m')
    i=$((i + 1))
  done
}

# ask_clone WHAT FILE -> PICKED: the path of a git clone, typed in. The last
# typed path, remembered in FILE, is the start value.
ask_clone() {
  local what="$1" file="$STATE/$2" path=""
  if [ -r "$file" ]; then read -r path <"$file" || true; fi
  path="$(gum input --header="Path to the $what clone" --value="${path:-$HOME/}")" || return 1
  path="${path/#\~/$HOME}"
  path="$(realpath -m "$path")"
  if ! git -C "$path" rev-parse --git-dir >/dev/null 2>&1; then
    STATUS="${ tilde "$path"; } is not a git clone"
    return 1
  fi
  mkdir -p "$STATE"
  printf '%s\n' "$path" >"$file"
  PICKED="$path"
}

# ask_branch PATH CURRENT -> PICKED: a local branch of the clone at PATH.
ask_branch() {
  local branches=() b args=()
  mapfile -t branches < <(git -C "$1" for-each-ref --sort=-committerdate --format='%(refname:short)' refs/heads)
  [ "${#branches[@]}" -gt 0 ] || {
    STATUS="${ tilde "$1"; } has no branches"
    return 1
  }
  for b in "${branches[@]}"; do args+=("$b" "$b"); done
  choose "Branch of ${ tilde "$1"; }, newest first" "$2" "${args[@]}"
}

# The setting whose choices show below its row, and those choices.
OPEN="" OPEN_KEYS=()
# The digits typed into that list.
TYPED=""

# Shows the choices of ID in the menu, with the cursor on the current one. A setting which is on
# or off switches instead.
open_choices() {
  local id="$1" k
  if lock "$id" >/dev/null; then
    STATUS="${TITLE[$id]}: ${ lock "$id"; }"
    return
  fi
  [ "$id" != cardprofile ] || PROFILES_OF=""
  update_card_profiles
  mapfile -t OPEN_KEYS < <(choices "$id")
  case "${OPEN_KEYS[*]}" in
    "1 0" | "off on" | "wayland x11")
      cycle "$id" right
      return
      ;;
  esac
  [ -z "${RANGE[$id]:-}" ] || OPEN_KEYS+=("<typed>")
  [[ $ESTIMATED_IDS != *" $id "* ]] || estimate_choices "$id" "${OPEN_KEYS[@]}"
  OPEN="$id" TYPED="" NAMING="" at="choice:${OPEN_KEYS[0]:-}"
  for k in "${OPEN_KEYS[@]}"; do [ "$k" != "${VAL[$id]}" ] || at="choice:$k"; done
}

# Adds the choices of the open setting to the args of main_menu, below its value.
choice_rows() {
  local i k text
  lines_for "$OPEN" "${OPEN_KEYS[@]}"
  for i in "${!OPEN_KEYS[@]}"; do
    k="${OPEN_KEYS[i]}"
    args+=("$RAIL${ printf "%22s" ""; }${LINES_OUT[i]}" "choice:$k")
    text="${ describe "$OPEN" "$k"; }"
    if [ "$k" = "<typed>" ] && [ -n "$TYPED" ] && check "$OPEN" "$TYPED"; then text="${ label "$OPEN" "$TYPED"; }"; fi
    MENU_ABOUT["choice:$k"]="$text"
    [ -z "${HELP[$OPEN]:-}" ] || MENU_ABOUT["choice:$k"]="${text:+$text$'\n\n'}$GRAY${HELP[$OPEN]}"
  done
}

# Sets ID to one of its choices, and asks for what it needs. Fails if the old value stays.
pick_choice() {
  local id="$1" typed what path kind PICKED="$2"
  case "$id:$PICKED" in
    *:"<typed>")
      if [ -z "$TYPED" ] || ! check "$id" "$TYPED"; then
        STATUS="${TITLE[$id]}: type a number, ${RANGE[$id]/../ to }"
        return 1
      fi
      PICKED="$TYPED"
      ;;
    *_src:"<ref>")
      typed="${VAL[$id]#ref:}"
      [[ ${VAL[$id]} == ref:* ]] || typed="${ original_ref "${ src_input "$id"; }"; }" || typed=""
      typed="$(gum input --header="${TITLE[$id]}: a flake ref, e.g. github:owner/repo/branch or git+file:///path" --value="$typed")" || return 1
      if ! check "$id" "ref:$typed"; then
        STATUS="\"$typed\" is not a flake ref"
        return 1
      fi
      PICKED="ref:$typed"
      ;;
    prefix:"<cmd>")
      typed="${VAL[$id]#cmd:}"
      [ "$typed" != none ] || typed=""
      typed="$(gum input --header="${TITLE[$id]}: osu's command goes after it, e.g. mangohud" --value="$typed")" || return 1
      if ! check "$id" "cmd:$typed"; then
        STATUS="${TITLE[$id]}: no command typed; pick none to start osu without one"
        return 1
      fi
      PICKED="cmd:$typed"
      ;;
    *_src:"<"*)
      kind="$PICKED"
      if [ "$id" = osu_src ]; then what=osu; else what=osu-framework; fi
      ask_clone "$what" "${FILE[$id]}-clone" || return 1
      path="$PICKED"
      if [ "$kind" = "<tree>" ]; then
        PICKED="tree:$path"
      else
        # The cursor starts on the current branch, if it is of the same clone.
        typed=""
        [[ ${VAL[$id]} != "branch:$path@"* ]] || typed="${VAL[$id]##*@}"
        ask_branch "$path" "$typed" || return 1
        PICKED="branch:$path@$PICKED"
      fi
      ;;
  esac
  set_pick "$id" "$PICKED"
}

# set_pick ID V: sets a pick. A new sample rate scales a picked period size, so
# that its length in ms stays about the same. A power of two, as the menu lists,
# stays one: the nearest to the scaled size, so 256 frames stay 256 from 44.1 to
# 48 kHz and become 512 at 96 kHz. Typed sizes scale exactly.
set_pick() {
  local id="$1" v="$2" old="${VAL[$1]}" period p
  VAL[$id]="$v" ORIGIN[$id]=remembered
  [ "$id" = rate ] && [ "$v" != "$old" ] && is_number "${VAL[period]}" && ! lock period >/dev/null || return 0
  [ "$v" != unset ] || v=$DEFAULT_RATE
  [ "$old" != unset ] || old=$DEFAULT_RATE
  period=$(((VAL[period] * v + old / 2) / old))
  if ((VAL[period] & (VAL[period] - 1))); then :; else
    for ((p = 1; p * 2 <= period; p *= 2)); do :; done
    # Nearest on a log scale: 2p is nearer if period > p * sqrt(2).
    ((period * period <= 2 * p * p)) && period=$p || period=$((2 * p))
  fi
  [ "$period" -ge 8 ] || period=8
  [ "$period" -le 8192 ] || period=8192
  [ "$period" = "${VAL[period]}" ] && return 0
  STATUS="${TITLE[period]}: ${VAL[period]} → $period frames, ${ ms "$period" "$v"; } at $v Hz"
  VAL[period]="$period" ORIGIN[period]=remembered
}

# cycle ID left|right: sets ID to the previous or the next of its choices which need no typing or
# prompt.
cycle() {
  local id="$1" step=1 keys=() k list=() i cur=-1
  if lock "$id" >/dev/null; then
    STATUS="${TITLE[$id]}: ${ lock "$id"; }"
    return
  fi
  [ "$2" = right ] || step=-1
  mapfile -t keys < <(choices "$id")
  for k in "${keys[@]}"; do [[ $k == "<"* ]] || list+=("$k"); done
  [ "${#list[@]}" -gt 0 ] || return 0
  for i in "${!list[@]}"; do [ "${list[i]}" != "${VAL[$id]}" ] || cur="$i"; done
  if [ "$cur" -lt 0 ]; then
    i=0
  else
    i=$((cur + step))
    # Numbers stop at the smallest and the largest one. The others go around.
    [ -n "${RANGE[$id]:-}" ] || i=$(((i + ${#list[@]}) % ${#list[@]}))
    [ "$i" -ge 0 ] && [ "$i" -lt "${#list[@]}" ] || return 0
  fi
  set_pick "$id" "${list[i]}"
}

# Whether the compositor offers xx_presentation_deadline_v1: yes, no, or unknown (no Wayland
# session, or no answer). Asked once, as the compositor does not add the protocol later.
COMPOSITOR_DEADLINE=""
check_compositor_deadline() {
  [ -z "$COMPOSITOR_DEADLINE" ] || return 0
  local globals
  if [ -z "${WAYLAND_DISPLAY:-}" ] || ! globals="$(timeout 2 wayland-info 2>/dev/null)"; then
    COMPOSITOR_DEADLINE=unknown
  elif [[ $globals == *"'xx_presentation_deadline_manager_v1'"* ]]; then
    COMPOSITOR_DEADLINE=yes
  else
    COMPOSITOR_DEADLINE=no
  fi
}

deadline_support_text() {
  case "$COMPOSITOR_DEADLINE" in
    yes) good "the compositor reports its deadline" ;;
    no) warn "the compositor does not report its deadline: frame pacing works as with this off" ;;
  esac
}

# row_warning ID: what to know about the pick, next to its row.
row_warning() {
  warning "$1"
  # Only their variables get here without a device. Through PipeWire they only size
  # osu's connection to it, and PipeWire's quantum and buffer add their latency on top.
  if [ "${VAL[device]}" = skip ] && [[ " rate period periods " == *" $1 "* ]] && is_number "${VAL[$1]}" && visible "$1"; then
    warn "pick a card as the ALSA device: with osu's Default output, PipeWire adds its own latency"
  fi
}

# summary PAGE: the picks on the page in one line. What has its usual value shows only where the
# line is empty without it.
summary() {
  local out="" id frames
  add() { if [ -n "${CHANGES_ONLY:-}" ]; then out+="${out:+ · }$2"; else out+="${out:+$GRAY · }$1$2"$'\e[0m'; fi; }
  item() { [ -n "${CHANGES_ONLY:-}" ] || add "$@"; }
  picked() {
    [ -z "${CHANGES_ONLY:-}" ] || [ "${VAL[$1]}" != "${DEFAULT[$1]}" ] || return 0
    add "${ value_color "$1" "${VAL[$1]}"; }" "${2:-${ label "$1" "${VAL[$1]}"; }}"
  }
  case "$1" in
    game)
      picked osu
      for id in osu_src fw_src; do
        ! visible "$id" || [ "${VAL[$id]}" = locked ] || picked "$id" "${TITLE[$id]% source}: ${ label "$id" "${VAL[$id]}"; }"
      done
      ;;
    graphics)
      picked video
      if visible mesa && [ "${VAL[mesa]}" = off ]; then
        item $'\e[0m' "system Mesa"
      elif visible mesa; then
        picked mesa "patched Mesa"
        [ "${VAL[mesa_trim]}" = 1 ] || picked mesa_trim "no stutter fix"
        [ "${VAL[mesa_scanout]}" = 1 ] || picked mesa_scanout "no direct scanout fix"
      fi
      ;;
    sound)
      picked device
      for id in cardprofile:current volume:desktop rate:unset; do
        ! visible "${id%%:*}" || [ "${VAL[${id%%:*}]}" = "${id#*:}" ] || picked "${id%%:*}"
      done
      if visible periods; then
        frames="${ALSAFORCE_BUFFER:-$((VAL[period] * VAL[periods]))}"
        picked period "${ ms "$frames" "${ rate; }"; } buffer"
      elif visible period && [ -z "${ALSAFORCE_BUFFER:-}" ]; then
        item $'\e[0m' "$((2 * DEFAULT_PERIOD_MS)) ms buffer"
      fi
      ;;
    input)
      if ! visible update; then
        item "$GRAY" "${ unused_because update; }"
      else
        if ! visible pacing; then
          item $'\e[0m' "no frame pacing"
        elif [ "${VAL[pacing]}" = 0 ]; then
          picked pacing "no frame pacing"
        else
          picked pacing "frame pacing"
          [ "${VAL[slots]}" = 1 ] || picked slots "${VAL[slots]} frames per refresh"
          [ "${VAL[fresh]}" = 1 ] || picked fresh "no fresh input"
          [ "${VAL[deadline]}" = 1 ] || picked deadline "no compositor deadline"
        fi
        [ "${VAL[latecursor]}" = 0 ] || picked latecursor "late cursor"
        [ "${VAL[update]}" = unset ] || picked update "${ label update "${VAL[update]}"; } updates"
        [ "${VAL[keydelay]}" = 0 ] || picked keydelay "${ label keydelay "${VAL[keydelay]}"; } key delay"
      fi
      ;;
    extras)
      ! visible gamemode || [ "${VAL[gamemode]}" = 0 ] || picked gamemode gamemode
      ! visible framelog || [ "${VAL[framelog]}" = 0 ] || picked framelog "frame log"
      [ "${VAL[prefix]}" = none ] || picked prefix
      [ -n "$out" ] || item $'\e[0m' "none on"
      ;;
  esac
  printf '%s' "$out"
}

# The line along an open group.
RAIL=$'\e[38;5;240m│\e[0m '

# undo ROW: sets what the row of the menu stands for back to the values of the last launch: a
# setting, a group, or all of them.
undo() {
  local ids=("${IDS[@]}") id undone=0
  case "$1" in
    page:*) read -r -a ids <<<"${PAGE_IDS[${1#page:}]}" ;;
    launch* | doctor | profile) ;;
    *) ids=("$1") ;;
  esac
  for id in "${ids[@]}"; do
    [ "${VAL[$id]}" != "${SAVED[$id]}" ] || continue
    # Alone, the rate takes the period along, as when it is changed.
    [ "${ids[*]}" != rate ] || set_pick rate "${SAVED[rate]}"
    VAL[$id]="${SAVED[$id]}" ORIGIN[$id]="${SAVED_ORIGIN[$id]}" undone=1
  done
  [ "$undone" = 1 ] || ! has_changes || STATUS="nothing changed here: u on Profile undoes all changes"
}

# Adds the rows for the settings of PAGE to the args of main_menu.
page_rows() {
  local page="$1" section id line value problem title text
  read -r -a section <<<"${PAGE_IDS[$page]}"
  for id in "${section[@]}"; do
    # A greyed-out row has no value to show: its setting is not used.
    if visible "$id"; then
      value="${ label "$id" "${VAL[$id]}"; }"
      # The usual source needs no name here.
      [[ $id != *_src || ${VAL[$id]} != locked ]] || value="${ src_from "$id" locked; }"
    elif [ "$id" = periods ] && visible period; then
      # osu asks for 10 ms, and BASS makes it at least two periods.
      value="$((2 * DEFAULT_PERIOD_MS)) ms · osu default"
    else
      value="—"
    fi
    # A value changed since the last launch gets a yellow dot.
    if visible "$id"; then
      value="${ value_color "$id" "${VAL[$id]}"; }$value"$'\e[0m'
      [ "${VAL[$id]}" != unset ] || value+="$GRAY · osu default"$'\e[0m'
      [[ $id != *_src || ${VAL[$id]} == ref:* || ${VAL[$id]} == locked ]] || value+="$GRAY · ${ src_from "$id" "${VAL[$id]}"; }"$'\e[0m'
      [ "$id" != device ] || [ -z "${DEVICE_NAME[${VAL[$id]}]:-}" ] || value+="$GRAY · ${DEVICE_NAME[${VAL[$id]}]}"$'\e[0m'
      [ "${VAL[$id]}" = "${SAVED[$id]:-}" ] || value+=" "$'\e[33m●\e[0m'
    fi
    # Padded by characters: printf pads by bytes.
    title="${ROW_TITLE[$id]:-${TITLE[$id]}}"
    title="$RAIL$title${ printf "%*s" "$((23 - ${#title}))" ""; }"
    text="${ about "$id"; }"
    [[ $text == osu* ]] || text="${text^}"
    # Rows which the other picks make unused stay, greyed out, so rows do not come and go.
    if ! visible "$id"; then
      line="$title $value"
      problem="${ unused_because "$id"; }"
      MENU_ABOUT[$id]="${problem^}"$'\n\n'"$GRAY$text"$'\n\n'"${ help "$id"; }"
      args+=($'\e[2m'"${line//$'\e[0m'/$'\e[0m\e[2m'}"$'\e[0m' "$id")
      continue
    fi
    line="$title $value"
    problem="${ row_warning "$id"; }"
    if [[ $id == osu || $id == pacing || $id == keydelay ]]; then
      # Short enough for the row.
      line+="${problem:+  $problem}"
      if [ "$id" = pacing ] && [ -n "$problem" ]; then
        case "$OSU_RENDERER" in
          *Vulkan) problem="osu! is set to Vulkan. Pick Automatic or OpenGL in osu!: Settings > Graphics > Renderer." ;;
          *) problem="osu! is set to VSync. Pick another frame limiter in osu!: Settings > Graphics > Frame limiter." ;;
        esac
      else
        problem=""
      fi
    elif [[ $problem == *⚠* ]]; then
      line+="  "$'\e[33m⚠\e[0m'
    fi
    MENU_ABOUT[$id]="$text${problem:+$'\n'$problem}"
    if lock "$id" >/dev/null; then MENU_ABOUT[$id]+=$'\n\n'"fixed: ${ lock "$id"; }"; fi
    MENU_ABOUT[$id]+=$'\n\n'"$GRAY${ help "$id"; }"
    args+=("$line" "$id")
    [ "$OPEN" != "$id" ] || choice_rows
  done
}

# Shows the menu until the user picks Launch; fails on Ctrl+Q. Each group of settings opens below
# its row, one at a time, and so do the choices of a setting.
# The cursor starts on Launch, so Enter builds and starts osu with the remembered picks.
main_menu() {
  local shown=0 page="" id other section=() args=() line header problem at=launch pad changed hint title
  local errors
  # Output between two frames would move the screen down: errors of building
  # the rows and of left and right show on the status line instead.
  errors="$(mktemp)"
  # Else the terminal keeps Ctrl+Q and Ctrl+S for itself.
  TTY_STATE="$(stty -g)"
  stty -ixon
  check_compositor_deadline
  read_osu_settings
  while :; do
    check_build
    # Another setting can make the one with the open list unused.
    [ -z "$OPEN" ] || [ "$OPEN" = profile ] || visible "$OPEN" || OPEN=""
    update_card_rates
    update_card_profiles
    changed=0
    args=()
    for id in "${IDS[@]}"; do [ "${VAL[$id]}" = "${SAVED[$id]:-}" ] || changed=1; done
    # Launch comes first, so that an open group does not move it.
    MENU_ABOUT=(
      [launch]="Starts osu."
      [launch_live]="Starts osu, and shows here what makes it stutter."
      [doctor]="Checks the settings of the system and a running osu."
      [profile]="Each profile keeps its own settings. Enter lists them, to switch, or to make or delete one."
    )
    args+=("${ printf "%-25s " Launch;}$LAUNCH_TEXT" launch "Launch with live view" launch_live Doctor doctor "" section)
    # The heading of the settings: they are the ones of the profile.
    line="${ printf "%-25s " Profile;}$PROFILE"
    [ "$changed" = 0 ] || line+="  "$'\e[33m●\e[0m'"$GRAY changed since last launch"$'\e[0m'
    [ "$changed" = 0 ] || MENU_ABOUT[profile]+=" u undoes all changes."
    args+=("$line" profile)
    if [ "$OPEN" = profile ]; then profile_rows; else PROFILE_NOTES=(); fi
    args+=("" section)
    for other in "${PAGES[@]}"; do
      title="${PAGE_TITLE[$other]}" pad=$((26 - ${#title}))
      problem=""
      read -r -a section <<<"${PAGE_IDS[$other]}"
      for id in "${section[@]}"; do
        if [ "${VAL[$id]}" != "${SAVED[$id]:-}" ]; then
          title+=" "$'\e[33m●\e[0m' pad=$((pad - 2))
          break
        fi
      done
      if [ "$other" = "$page" ]; then
        args+=("$title${ printf "%*s" "$pad" ""; }$GRAY▾"$'\e[0m' "page:$other")
        MENU_ABOUT["page:$other"]="Enter closes the group."
        page_rows "$other"
        continue
      fi
      line="$title${ printf "%*s" "$pad" ""; }${ summary "$other"; }"
      for id in "${section[@]}"; do
        visible "$id" || continue
        problem="${ row_warning "$id"; }"
        # Only what is wrong: the open group also tells what works.
        [[ $problem != *⚠* ]] || break
        problem=""
      done
      MENU_ABOUT["page:$other"]="Enter shows the settings."
      # The line names several settings.
      [ "$id" != pacing ] || problem="${problem/⚠ /⚠ frame pacing }"
      if [ "$other" = game ] || { [ -n "$problem" ] && [ "$id" = pacing ]; }; then
        line+="${problem:+  $problem}"
      elif [ -n "$problem" ]; then
        # The text is long, and shows below while the cursor is here.
        line+="  "$'\e[33m⚠\e[0m'
        MENU_ABOUT["page:$other"]+=$'\n'"$problem"
      fi
      args+=("$line" "page:$other")
    done 2>>"$errors"
    [ -z "${OSU_PERF_LAUNCHER_KEYS:-}" ] ||
      args+=("" section "$GRAY$OSU_PERF_LAUNCHER_KEYS"$'\e[0m' section)
    if [ -s "$errors" ]; then
      STATUS="${ warn "$(head -n 1 "$errors")"; }"
      : >"$errors"
    fi
    # The header keeps its height, so the rows do not move: the status line is blank when there is
    # nothing to show.
    header="osu-perf"
    header+=$'\n'"${STATUS//$'\n'/; }"
    STATUS=""
    MENU_POLL=estimate_poll
    hint="↑↓ move • enter open"
    [ -z "$page" ] || hint="↑↓ move • ←→ change • enter open • esc close"
    if [ -n "$NAMING" ]; then
      MENU_TYPE=name hint="type a name • enter make it • esc cancel"
      [[ $NAMING == "<"* ]] || hint="${hint/make it/rename}"
    elif [ "$OPEN" = profile ]; then
      hint="↑↓ move • enter pick • r rename • del delete • esc close"
    elif [ -n "$OPEN" ]; then
      [ -z "${RANGE[$OPEN]:-}" ] || MENU_TYPE=digits
      hint="↑↓ move • enter pick${MENU_TYPE:+ • 0-9 type a number} • esc close"
    fi
    [ "$changed" = 0 ] || hint+=" • u undo"
    hint+=" • ctrl+q quit"
    # Keys pressed before the first frame, such as Enter while nix still downloads the launcher,
    # would start osu before anyone sees the menu.
    if [ "$shown" = 0 ]; then
      while read -rsn 1 -t 0.05 _; do :; done
      shown=1
    fi
    menu "$hint" "$header" "$at" "${args[@]}" || {
      MENU_POLL=""
      at="$PICKED"
      MENU_ABOUT=() MENU_TYPE=""
      # Esc is easy to press once too often on the way back from a list.
      if [ "$ACTION" != quit ] && [ -n "$NAMING" ]; then
        at="choice:$NAMING" NAMING=""
        continue
      elif [ "$ACTION" != quit ] && [ -n "$OPEN" ]; then
        at="$OPEN" OPEN=""
        continue
      elif [ "$ACTION" != quit ] && [ -n "$page" ]; then
        at="page:$page" page=""
        continue
      elif [ "$ACTION" != quit ]; then
        STATUS="Ctrl+Q quits"
        continue
      fi
      menu_erase
      rm -f "$errors"
      return 1
    }
    MENU_POLL="" MENU_ABOUT=() MENU_TYPE=""
    at="$PICKED"
    case "$ACTION:$PICKED" in
      # Not in the hints: Launch saves too.
      save:*)
        remember
        load_profile
        remember_profile
        STATUS="saved the profile \"$PROFILE\""
        ;;
      enter:launch | enter:launch_live)
        [ "$PICKED" != launch_live ] || LIVE_VIEW=1
        problem="${ problems; }"
        if [ -z "$problem" ]; then
          menu_erase
          rm -f "$errors"
          return 0
        fi
        STATUS="$problem" LIVE_VIEW=""
        ;;
      enter:doctor)
        menu_erase
        "$DOCTOR" || true
        printf "\nPress Enter to go back to the launcher.\n" >&2
        read -r _ || true
        ;;
      enter:profile)
        NAMING=""
        if [ "$OPEN" = profile ]; then OPEN=""; else OPEN=profile at="choice:$PROFILE"; fi
        ;;
      left:profile | right:profile) cycle_profile "$ACTION" ;;
      del:"choice:$PROFILE") [ "$OPEN" != profile ] || STATUS="the profile in use stays: switch to another one to delete it" ;;
      del:"choice:<"*) ;;
      del:choice:*)
        if [ "$OPEN" = profile ] && gum confirm "Delete the profile \"${PICKED#choice:}\" and its settings?" --default=false; then
          delete_profile "${PICKED#choice:}" || true
          at="choice:$PROFILE"
        fi
        ;;
      "enter:page:$page" | "left:page:$page") page="" OPEN="" NAMING="" ;;
      enter:page:* | right:page:*) page="${PICKED#page:}" OPEN="" NAMING="" ;;
      type:*)
        at="choice:${NAMING:-<typed>}"
        if [ "${#KEY}" = 1 ] && [[ $KEY == [[:graph:]] ]]; then
          if [ -n "$NAMING" ]; then TYPED="${TYPED:0:39}$KEY"; else TYPED="${TYPED:0:5}$KEY"; fi
        else
          TYPED="${TYPED%?}"
        fi
        ;;
      enter:choice:*)
        if [ "$OPEN" = profile ]; then
          if pick_profile "${PICKED#choice:}"; then at=profile OPEN="" NAMING=""; fi
        elif pick_choice "$OPEN" "${PICKED#choice:}"; then
          at="$OPEN" OPEN=""
        fi
        ;;
      left:choice:*) at="$OPEN" OPEN="" NAMING="" ;;
      right:choice:*) ;;
      "enter:$OPEN") OPEN="" ;;
      rename:profile | rename:choice:*)
        if [ "$PICKED" = profile ]; then
          OPEN=profile at="choice:$PROFILE"
        fi
        if [ "$OPEN" = profile ] && [[ $at != "choice:<"* ]]; then
          NAMING="${at#choice:}" TYPED="${at#choice:}"
        fi
        ;;
      rename:*) ;;
      undo:choice:*)
        # In the list of the profiles, it undoes all.
        undo "$OPEN"
        at="$OPEN" OPEN=""
        ;;
      undo:*) undo "$PICKED" ;;
      refresh:* | left:launch* | right:launch* | left:doctor | right:doctor | left:page:* | del:*) ;;
      *)
        # Greyed-out rows keep their value until they apply again; their text says why.
        if ! visible "$PICKED"; then
          :
        elif [ "$ACTION" = enter ]; then
          open_choices "$PICKED"
        else
          cycle "$PICKED" "$ACTION" 2>"$errors"
          # Held down on a slow computer, presses pile up: they all count before the next frame.
          while read -rt 0; do
            read_key
            if [ "$KEY" != "$ACTION" ]; then
              NEXT_KEY="$KEY"
              break
            fi
            cycle "$PICKED" "$ACTION" 2>"$errors"
          done
        fi
        ;;
    esac
  done
}

# --- the build --------------------------------------------------------------

# The osu! in PATH, if there is one.
path_osu() { command -v "osu!"; }

# What the osu! in PATH is, from the name of its nix store path: official
# (nixpkgs' osu-lazer-bin), patched (this launcher's build), unofficial (nixpkgs'
# osu-lazer, built from source), unknown, or missing.
PATH_KIND=""
path_kind() {
  [ -n "$PATH_KIND" ] || PATH_KIND="${ find_path_kind; }"
  echo "$PATH_KIND"
}
find_path_kind() {
  local bin real
  bin="${ path_osu; }" || {
    echo missing
    return
  }
  real="$(readlink -f "$bin")"
  case "$real" in
    /nix/store/*-osu-lazer-bin-*) echo official ;;
    /nix/store/*-osu-lazer-*-source/*) echo patched ;;
    /nix/store/*-osu-lazer-*) echo unofficial ;;
    *) echo unknown ;;
  esac
}

# Whether the picked osu reads the settings of the patched osu-framework.
reads_framework_settings() {
  [ "${VAL[osu]}" = source ] || { [ "${VAL[osu]}" = path ] && [ "${ path_kind; }" = patched ]; }
}

# The unlocked ref of a flake input of the launcher's flake, e.g.
# github:rszyma/osu/llm-perf-patches: where its latest version comes from.
# Fails if it is unknown. Reads its flake.lock, without nix.
# shellcheck disable=SC2016 # jq expands them
ORIGINAL_FILTER='.locks.nodes[.locks.nodes[.locks.root].inputs[$n]].original
  | if .type == "github" then "github:\(.owner)/\(.repo)\(if .ref then "/" + .ref else "" end)"
    elif .url then .url else empty end'
declare -A ORIGINAL_REF=()
original_ref() {
  if [ -z "${ORIGINAL_REF[$1]+x}" ]; then
    ORIGINAL_REF[$1]="$(jq -r --arg n "$1" "{ locks: . } | $ORIGINAL_FILTER" "${SELF_FLAKE#path:}/flake.lock" 2>/dev/null)" || ORIGINAL_REF[$1]=""
  fi
  [ -n "${ORIGINAL_REF[$1]}" ] && echo "${ORIGINAL_REF[$1]}"
}

# Adds the --override-input of source ID for flake input INPUT to OVERRIDES.
override_source() {
  local id="$1" input="$2" v="${VAL[$1]}" ref
  case "$v" in
    locked) return 0 ;;
    github)
      ref="${ original_ref "$input"; }" ||
        die "cannot find where $input comes from in the launcher's flake.lock"
      # Fetch the branch's newest commit, not one cached in the last hour.
      OVERRIDES+=(--override-input "$input" "$ref" --option tarball-ttl 0)
      ;;
    branch:*)
      v="${v#branch:}"
      OVERRIDES+=(--override-input "$input" "git+file://${v%@*}?ref=${v##*@}")
      ;;
    tree:*) OVERRIDES+=(--override-input "$input" "git+file://${v#tree:}") ;;
    ref:*) OVERRIDES+=(--override-input "$input" "${v#ref:}") ;;
  esac
}

# Whether the flake registry pins "nixpkgs" to the system's nixpkgs, as NixOS built from a flake
# does. Asked once.
SYSTEM_NIXPKGS=""
system_nixpkgs() {
  if [ -z "$SYSTEM_NIXPKGS" ]; then
    SYSTEM_NIXPKGS=no
    nix registry list 2>/dev/null | grep -q '^system flake:nixpkgs ' && SYSTEM_NIXPKGS=yes
  fi
  [ "$SYSTEM_NIXPKGS" = yes ]
}

# The version of PACKAGE (glibc or gcc) which the system's Mesa was built with, from its search path
# for libraries. Empty if there is none.
driver_version() {
  local store="/nix/store"
  { cat /run/opengl-driver/lib/{libEGL_mesa.so.0,libgallium-*.so} 2>/dev/null || true; } |
    grep -aoE "$store/[a-z0-9]{32}-$1-[0-9]+(\.[0-9]+)+" | sed "s/.*-$1-//" | sort -Vu | tail -n 1
}

# Sets NEEDS_SYSTEM to why osu has to be built with the system's nixpkgs, or to "" if the locked one
# works. On NixOS osu loads the system's Mesa from /run/opengl-driver, which needs a glibc and a
# libstdc++ at least as new as its own. With older ones, EGL fails. Checked once.
needs_system_nixpkgs() {
  local package locked driver
  if [ -z "${NEEDS_SYSTEM+x}" ]; then
    NEEDS_SYSTEM=""
    system_nixpkgs || return 1
    for package in glibc gcc; do
      if [ "$package" = glibc ]; then locked="$LOCKED_GLIBC"; else locked="$LOCKED_GCC"; fi
      driver="$(driver_version "$package")" || driver=""
      if [ -z "$locked" ] || [ -z "$driver" ]; then
        NEEDS_SYSTEM="cannot tell whether the graphics driver works with the locked one"
      elif [ "$(printf '%s\n' "$locked" "$driver" | sort -V | tail -n 1)" != "$locked" ]; then
        NEEDS_SYSTEM="the graphics driver needs $package $driver, the locked nixpkgs has $locked"
        break
      fi
    done
  fi
  [ -n "$NEEDS_SYSTEM" ]
}

# Whether the only GPUs are NVIDIA cards with NVIDIA's own driver, which Mesa cannot use.
only_nvidia() {
  local driver nvidia=1
  for driver in /sys/class/drm/card*/device/driver; do
    [ -e "$driver" ] || continue
    [ "$(basename "$(realpath "$driver")")" = nvidia ] || return 1
    nvidia=0
  done
  return "$nvidia"
}

# Whether osu needs Mesa from Nix: a build from Nix looks for the driver in /run/opengl-driver, which
# only NixOS has. An installed osu uses the driver of its system.
needs_driver() {
  [ ! -e /run/opengl-driver ] && [ -z "${__EGL_VENDOR_LIBRARY_FILENAMES:-}" ] &&
    [ "${VAL[osu]}" != path ] && ! only_nvidia
}

# The fixes picked for the patched Mesa, as in the names of its flake outputs.
mesa_fixes() {
  case "${VAL[mesa_trim]}${VAL[mesa_scanout]}" in
    11) echo trim-scanout ;;
    10) echo trim ;;
    01) echo scanout ;;
    *) echo none ;;
  esac
}

# What to build for the picks -> RECIPES, INSTALLABLES and OVERRIDES.
build_args() {
  local ref
  RECIPES="$SELF_FLAKE"
  INSTALLABLES=() OVERRIDES=()
  # The locked nixpkgs changes rarely, so osu is not rebuilt after each update of the system.
  ! needs_system_nixpkgs || OVERRIDES+=(--override-input nixpkgs nixpkgs)
  case "${VAL[osu]}" in
    source)
      INSTALLABLES+=("$RECIPES#osu-source^out")
      override_source osu_src osu-with-patches
      override_source fw_src osu-framework-with-patches
      ;;
    release)
      INSTALLABLES+=("$RECIPES#osu-release^out")
      # Always the newest release, not the one in flake.lock.
      ref="${ original_ref lazer-tracking; }" || die "cannot find where lazer-tracking comes from in the launcher's flake.lock"
      OVERRIDES+=(--override-input lazer-tracking "$ref" --option tarball-ttl 0)
      ;;
  esac
  if [ "${VAL[mesa]}" != off ] && visible mesa; then
    INSTALLABLES+=("$RECIPES#mesa-fix-${ mesa_fixes; }^out")
  elif needs_driver; then
    INSTALLABLES+=("$RECIPES#mesa^out")
  fi
  [ "${#INSTALLABLES[@]}" = 0 ] || command -v nix >/dev/null ||
    die "nix not found: osu-perf builds osu with the system's nix"
}

# What a build needs, from a dry run of nix: "built already", "nothing to
# build", "download X; build osu (1-2 min), 3 small", or "not checked: why".
# Nix knows download sizes, but not the sizes of what it builds: those get rough
# build times instead. Kept per combination of build picks for the session.
declare -A ESTIMATE=()
# The build rows whose lists show the estimate of each choice.
ESTIMATED_IDS=" osu "

# The key of the build picks in ESTIMATE, with ID set to VALUE if given.
build_key() {
  local id key="$ESTIMATE_PART:"
  for id in "${BUILD_IDS[@]}"; do
    if [ "$id" = "${1:-}" ]; then
      key+="$2|"
    elif visible "$id"; then
      key+="${VAL[$id]}|"
    else
      key+="-|"
    fi
  done
  echo "$key"
}

# The text for ESTIMATE from the log of a dry run which succeeded.
# shellcheck disable=SC2329 # called from estimate_poll
parse_estimate() {
  local log="$1" line names=() others=0 fetch="" name todo=() building=0 text
  while IFS= read -r line; do
    case "$line" in
      "this derivation will be built:" | "these "*" derivations will be built:") building=1 ;;
      "  /nix/store/"*.drv)
        [ "$building" = 1 ] || continue
        # /nix/store/<hash>-<name>.drv
        name="${line##*/}" name="${name#*-}" name="${name%.drv}"
        case "$name" in
          mesa-*) names+=("Mesa (5-20 min)") ;;
          osu-lazer-*-source) names+=("osu (1-2 min)") ;;
          *) others=$((others + 1)) ;;
        esac
        ;;
      "this path will be fetched ("* | "these "*" paths will be fetched ("*)
        building=0
        fetch="${line#*(}" fetch="${fetch%% download*}"
        ;;
      "  "*) ;;
      *) building=0 ;;
    esac
  done <"$log"


  [ -z "$fetch" ] || todo+=("download $fetch")
  if [ "${#names[@]}" -gt 0 ] || [ "$others" -gt 0 ]; then
    [ "$others" = 0 ] || names+=("$others small")
    line="build ${names[0]}"
    for name in "${names[@]:1}"; do line+=", $name"; done
    todo+=("$line")
  fi
  text="built already"
  if [ "${#todo[@]}" != 0 ]; then
    text="${todo[0]}"
    [ "${#todo[@]}" = 1 ] || text+="; ${todo[1]}"
  fi
  echo "$text"
}

# The text for ESTIMATE from the log of a dry run which failed.
# shellcheck disable=SC2329 # called from estimate_poll
estimate_error() {
  local line
  line="$(grep -m 1 '^error:' "$1" || tail -n 1 "$1")"
  echo "not checked: ${line#error: }"
}

# Which part of the build an estimate covers: all of it (Launch), or only osu or
# the Mesa fix (their pickers, so a choice shows only what it builds itself).
ESTIMATE_PART=all

# Keeps the INSTALLABLES of ESTIMATE_PART.
estimate_part() {
  local i keep=()
  for i in "${INSTALLABLES[@]}"; do
    case "$ESTIMATE_PART:$i" in
      all:* | osu:*#osu-* | mesa:*#mesa-fix-*) keep+=("$i") ;;
    esac
  done
  INSTALLABLES=("${keep[@]}")
}

# The part of the build which the picker of ID shows.
part_of() {
  case "$1" in
    osu) echo osu ;;
    mesa | mesa_trim | mesa_scanout) echo mesa ;;
    *) echo all ;;
  esac
}

# The checks run in the background, so the screen and the pickers stay
# usable: one dry run per combination of build picks, by its key.
declare -A EST_PID=() EST_LOG=()
SCREEN_KEY=""

# Starts the check of the build picks, with ID set to VALUE if given, unless
# it is known or running.
estimate_start() {
  local id="${1:-}" saved="" key
  if [ -n "$id" ]; then saved="${VAL[$id]}" VAL[$id]="$2"; fi
  key="${ build_key; }"
  if [ -z "${ESTIMATE[$key]+x}" ] && [ -z "${EST_PID[$key]:-}" ]; then
    build_args
    estimate_part
    if [ "${#INSTALLABLES[@]}" = 0 ]; then
      ESTIMATE[$key]="nothing to build"
    else
      EST_LOG[$key]="$(mktemp)"
      nix build --dry-run "${INSTALLABLES[@]}" "${OVERRIDES[@]}" </dev/null >/dev/null 2>"${EST_LOG[$key]}" &
      EST_PID[$key]=$!
    fi
  fi
  [ -z "$id" ] || VAL[$id]="$saved"
}

# Stops the check with key KEY, or all of them.
estimate_stop() {
  local key keys=("$@")
  [ "$#" -gt 0 ] || keys=("${!EST_PID[@]}")
  for key in "${keys[@]}"; do
    [ -n "${EST_PID[$key]:-}" ] || continue
    kill "${EST_PID[$key]}" 2>/dev/null || true
    wait "${EST_PID[$key]}" 2>/dev/null || true
    rm -f "${EST_LOG[$key]}"
    unset "EST_PID[$key]" "EST_LOG[$key]"
  done
}

# Keeps the results of the checks which are done: fails if none is.
# shellcheck disable=SC2329 # called through MENU_POLL
estimate_poll() {
  local key status done=1
  for key in "${!EST_PID[@]}"; do
    ! kill -0 "${EST_PID[$key]}" 2>/dev/null || continue
    status=0
    wait "${EST_PID[$key]}" || status=$?
    if [ "$status" = 0 ]; then
      ESTIMATE[$key]="$(parse_estimate "${EST_LOG[$key]}")"
    else
      ESTIMATE[$key]="$(estimate_error "${EST_LOG[$key]}")"
    fi
    rm -f "${EST_LOG[$key]}"
    unset "EST_PID[$key]" "EST_LOG[$key]"
    done=0
  done
  return "$done"
}

# The estimate of the current build picks with ID set to VALUE (or as they are),
# if there is one.
estimate_of() {
  local key
  key="${ build_key "$@"; }"
  [ -n "${ESTIMATE[$key]+x}" ] && echo "${ESTIMATE[$key]}"
}

# Whether the check of the build picks with ID set to VALUE runs.
estimate_running() {
  local key
  key="${ build_key "$@"; }"
  [ -n "${EST_PID[$key]:-}" ]
}

# Starts the checks of every choice of ID, for its picker.
estimate_choices() {
  local id="$1" k ESTIMATE_PART
  ESTIMATE_PART="${ part_of "$1"; }"
  shift
  for k in "$@"; do
    [[ $k == "<"* ]] || estimate_start "$id" "$k"
  done
}

# ESTIMATE text with signs: a green check for what is built (or cached), a
# yellow arrow for a download.
pretty_estimate() {
  local g=$'\e[32m' y=$'\e[33m' r=$'\e[0m'
  case "$1" in
    "built already" | "nothing to build") echo "${g}✔${r} ready" ;;
    download*) echo "${y}↓${r} $1" ;;
    *) echo "$1" ;;
  esac
}

# Sets LAUNCH_TEXT to what Launch has to do first, and starts the check if
# it is not known yet.
LAUNCH_TEXT=""
check_build() {
  local text key
  # A change of the build picks stops the check of the picks before.
  key="${ build_key; }"
  [ -z "$SCREEN_KEY" ] || [ "$SCREEN_KEY" = "$key" ] || estimate_stop "$SCREEN_KEY"
  SCREEN_KEY="$key"
  estimate_start
  if ! text="${ estimate_of; }"; then
    LAUNCH_TEXT="checking if osu has to be built…"
    return 0
  fi
  LAUNCH_TEXT="${ pretty_estimate "$text"; }"
}

# Makes PATHS, the outputs of INSTALLABLES in their order, GC roots in
# $STATE/gc-roots, named after the installable.
keep_builds() {
  local i name paths=("$@")
  mkdir -p "$STATE/gc-roots"
  # The roots of the launcher before there was one per kind.
  rm -f "$STATE/gc-root" "$STATE/gc-root-1"
  # The Mesa roots of the launcher from before the system nixpkgs option was dropped.
  rm -f "$STATE"/gc-roots/mesa-fix-{pinned,system} \
    "$STATE"/gc-roots/mesa-fix-{pinned,system}-{trim-scanout,trim,scanout,none}
  for i in "${!INSTALLABLES[@]}"; do
    name="${INSTALLABLES[i]##*#}" name="${name%^*}"
    nix build --out-link "$STATE/gc-roots/$name" "${paths[i]}" 2>/dev/null ||
      info "warning: cannot keep $name from garbage collection"
  done
}

# Builds the picked osu (and Mesa) -> OSU_BIN, EGL_VENDOR_FILE.
# The state directory keeps a GC root of the newest build of each kind (osu-source,
# osu-release, and each Mesa: mesa-fix-trim, …), so a garbage collection keeps
# them all, and switching between them does not rebuild.
build() {
  local out paths=() builder status
  build_args
  OSU_BIN="" EGL_VENDOR_FILE="" DRIVER=""
  if [ "${VAL[osu]}" = path ]; then
    OSU_BIN="${ path_osu; }" || die "no osu! in \$PATH"
  fi
  [ "${#INSTALLABLES[@]}" != 0 ] || return 0

  mkdir -p "$STATE"
  local cmd=(nix build --print-out-paths --no-link "${INSTALLABLES[@]}" "${OVERRIDES[@]}")
  [ -z "${NEEDS_SYSTEM:-}" ] || info "with the system's nixpkgs: $NEEDS_SYSTEM"
  info "building: ${cmd[*]}"
  if have_terminal; then
    out="$("${cmd[@]}")" || die "the build failed"
  else
    # Without a terminal the build is invisible: tell when it takes a while, and when it fails.
    "${cmd[@]}" >"$STATE/build.out" 2>"$STATE/build.log" &
    builder=$!
    for _ in $(seq 30); do
      kill -0 "$builder" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$builder" 2>/dev/null; then notify "Building osu…" "The log is in $STATE/build.log"; fi
    status=0
    wait "$builder" || status=$?
    if [ "$status" != 0 ]; then
      notify -u critical "osu build failed" "$(tail -n 5 "$STATE/build.log")"
      die "the build failed; see $STATE/build.log"
    fi
    out="$(cat "$STATE/build.out")"
  fi
  mapfile -t paths <<<"$out"
  keep_builds "${paths[@]}"
  # One path per installable, in their order: osu (unless from PATH), then Mesa.
  if [ -z "$OSU_BIN" ]; then
    OSU_BIN="${paths[0]}/bin/osu!"
    [ -x "$OSU_BIN" ] || die "the build has no bin/osu!: ${paths[0]}"
    paths=("${paths[@]:1}")
  fi
  if [ "${VAL[mesa]}" != off ] && visible mesa; then
    EGL_VENDOR_FILE="${paths[0]}/share/glvnd/egl_vendor.d/50_mesa.json"
    [ -r "$EGL_VENDOR_FILE" ] || die "the patched Mesa has no $EGL_VENDOR_FILE"
    ! needs_driver || DRIVER="${paths[0]}"
  elif needs_driver; then
    DRIVER="${paths[0]}"
  fi
}

# --- the device -------------------------------------------------------------

# The sample rates the picked device plays, for the checks of the rate:
# CARD_RATES is "list R1 R2 …" or "range MIN MAX", or empty if unknown.
# USB cards list theirs in /proc (also while PipeWire uses the card); others
# tell them when opened, which fails while the card is busy.
CARD_RATES="" CARD_RATES_OF=""
CARD_USB_SPEED="" # in Mbit/s, empty for other cards
# The profiles which PipeWire has for the picked card, without "off": their names in its order, and
# by name their descriptions and whether something is plugged in for them (yes, no or unknown).
PROFILES_OF="" PROFILE_NOW=""
PROFILE_NAMES=()
declare -A PROFILE_DESC=() PROFILE_AVAILABLE=()
update_card_profiles() {
  local key="${VAL[device]}" k i idx="" name desc available now
  [ "$key" != "$PROFILES_OF" ] || return 0
  PROFILES_OF="$key" PROFILE_NOW="" PROFILE_NAMES=() PROFILE_DESC=() PROFILE_AVAILABLE=()
  [ "$key" != skip ] || return 0
  while IFS=$'\t' read -r k i _; do [ "$k" != "$key" ] || idx="$i"; done < <(list_devices)
  [ -n "$idx" ] || return 0
  while IFS=$'\t' read -r now available name desc; do
    [ "$now" != 1 ] || PROFILE_NOW="$name"
    [ "$name" != off ] || continue
    PROFILE_NAMES+=("$name")
    PROFILE_DESC[$name]="$desc" PROFILE_AVAILABLE[$name]="$available"
  done < <(timeout 3 pw-dump 2>/dev/null | jq -r --arg c "$idx" 'first(.[]
    | select(.type == "PipeWire:Interface:Device" and (.info.props["alsa.card"] | tostring) == $c))
    | .info.params.Profile[0].index as $now | .info.params.EnumProfile[]?
    | [if .index == $now then 1 else 0 end, .available // "unknown", .name, .description // .name] | @tsv' 2>/dev/null)
}

update_card_rates() {
  local key="${VAL[device]}" k i idx="" dev file line rates="" in_playback=0 re
  [ "$key" != "$CARD_RATES_OF" ] || return 0
  CARD_RATES_OF="$key" CARD_RATES="" CARD_USB_SPEED=""
  [ "$key" != skip ] || return 0
  while IFS=$'\t' read -r k i _; do [ "$k" != "$key" ] || idx="$i"; done < <(list_devices)
  [ -n "$idx" ] || return 0
  file="/sys/class/sound/card$idx/device/../speed"
  [ ! -r "$file" ] || read -r CARD_USB_SPEED <"$file" || true
  dev="${key##*,}"
  file="/proc/asound/card$idx/stream$dev"
  if [ -r "$file" ]; then
    re='^ +Rates: ([0-9]+) - ([0-9]+) \(continuous\)$'
    while IFS= read -r line; do
      case "$line" in
        Playback:) in_playback=1 ;;
        Capture:) in_playback=0 ;;
        *Rates:*)
          [ "$in_playback" = 1 ] || continue
          if [[ $line =~ $re ]]; then
            CARD_RATES="range ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
            return 0
          fi
          line="${line#*Rates: }"
          rates+=" ${line//,/}"
          ;;
      esac
    done <"$file"
    [ -z "$rates" ] || CARD_RATES="list$rates"
    return 0
  fi
  # RATE: 48000, or RATE: [8000 192000]
  line="$(aplay -D "hw:$idx,$dev" --dump-hw-params -d 1 /dev/zero 2>&1 >/dev/null | grep -m 1 '^RATE:')" || return 0
  line="${line#RATE: }" line="${line//[\[\]()]/}"
  read -r -a rates <<<"$line"
  if [ "${#rates[@]}" = 1 ]; then CARD_RATES="list ${rates[0]}"; else CARD_RATES="range ${rates[0]} ${rates[1]}"; fi
}

# Whether the picked device plays sample rate RATE: fails if it does not,
# and with status 2 if that is unknown.
card_plays() {
  local r
  read -r -a r <<<"$CARD_RATES"
  case "${r[0]:-}" in
    list) [[ " ${r[*]:1} " == *" $1 "* ]] ;;
    range) [ "$1" -ge "${r[1]}" ] && [ "$1" -le "${r[2]}" ] ;;
    *) return 2 ;;
  esac
}

# The rates of the picked device as text, e.g. "44100, 48000" or "8000-192000".
card_rates_text() {
  local r
  read -r -a r <<<"$CARD_RATES"
  case "${r[0]:-}" in
    list)
      local text="${r[*]:1}"
      echo "${text// /, } Hz"
      ;;
    range) echo "${r[1]}-${r[2]} Hz" ;;
  esac
}

# KEY -> CARD_INDEX and BASS_NAME. Warns when an earlier device has the same
# BASS name: osu picks the first device with that name.
resolve_device() {
  local key idx name earlier=()
  CARD_INDEX="" BASS_NAME=""
  while IFS=$'\t' read -r key idx name; do
    if [ "$key" = "$KEY" ]; then
      CARD_INDEX="$idx" BASS_NAME="$name"
    elif [ -z "$CARD_INDEX" ]; then
      earlier+=("$name")
    fi
  done < <(list_devices)
  [ -n "$CARD_INDEX" ] || die "no playback device $KEY (see aplay -l)"
  for name in "${earlier[@]}"; do
    if [ "$name" = "$BASS_NAME" ]; then
      info "warning: an earlier device has the same name \"$BASS_NAME\"; osu plays on that one"
      break
    fi
  done
}

# Points osu at BASS_NAME. osu reads the file on start and writes it on exit.
# A symlinked file gets edited at its target, so the symlink stays.
set_osu_device() {
  local ini line found=0
  ini="$(realpath -m "$FRAMEWORK_INI")"
  mkdir -p "$(dirname "$ini")"
  TMP="$(mktemp "$ini.XXXXXX")" || die "cannot write $ini"
  chmod 644 "$TMP" # mktemp makes it 0600
  if [ -f "$ini" ]; then
    chmod --reference="$ini" "$TMP"
    while IFS= read -r line || [ -n "$line" ]; do
      if [[ $line =~ ^[[:space:]]*AudioDevice[[:space:]]*= ]]; then
        line="AudioDevice = $BASS_NAME"
        found=1
      fi
      printf '%s\n' "$line"
    done <"$ini" >"$TMP"
  fi
  [ "$found" = 1 ] || printf 'AudioDevice = %s\n' "$BASS_NAME" >>"$TMP"
  mv "$TMP" "$ini"
  TMP=""
}

# --- taking the card from PipeWire ------------------------------------------
# Same as pavucontrol -> Configuration -> Off: PipeWire closes the card and
# desktop audio keeps going on the other cards. The old profile comes back on
# exit. Without PipeWire, only the busy check runs.
# PipeWire mutes the outputs of a card that it turns off (on laptops: Speaker
# and Headphone), so the mixer state from before comes back once it lets go.
# The volume row then sets the card's volume, which the desktop's volume keys
# do not reach while osu runs.

PW_DEVICE="" PW_NAME="" PW_PROFILE="" MIXER_STATE=""

take_card() {
  local dump="" off profile free=0 pcms want="" now
  dump="$(pw-dump 2>/dev/null)" || dump=""
  if [ -n "$dump" ]; then
    PW_DEVICE="$(jq -r --arg c "$CARD_INDEX" 'first(.[]
      | select(.type == "PipeWire:Interface:Device"
        and (.info.props["alsa.card"] | tostring) == $c) | .id) // empty' <<<"$dump")"
  fi
  if [ -n "$PW_DEVICE" ]; then
    PW_NAME="$(jq -r --argjson d "$PW_DEVICE" 'first(.[] | select(.id == $d)
      | .info.props["device.name"]) // empty' <<<"$dump")"
    off="$(jq -r --argjson d "$PW_DEVICE" 'first(.[] | select(.id == $d)
      | .info.params.EnumProfile[]? | select(.name == "off") | .index) // empty' <<<"$dump")"
    profile="$(jq -r --argjson d "$PW_DEVICE" 'first(.[] | select(.id == $d)
      | .info.params.Profile[0].index) // empty' <<<"$dump")"
    if [[ ${VAL[cardprofile]} == name:* ]]; then
      want="$(jq -r --argjson d "$PW_DEVICE" --arg n "${VAL[cardprofile]#name:}" 'first(.[] | select(.id == $d)
        | .info.params.EnumProfile[]? | select(.name == $n) | .index) // empty' <<<"$dump")"
      if [ -z "$want" ]; then
        info "warning: $KEY has no profile \"${VAL[cardprofile]#name:}\"; it keeps the one it has"
      elif [ "$want" != "$profile" ]; then
        wpctl set-profile "$PW_DEVICE" "$want" || true
        now=""
        for _ in $(seq 20); do
          now="$(pw-dump "$PW_DEVICE" 2>/dev/null | jq -r --argjson d "$PW_DEVICE" 'first(.[] | select(.id == $d)
            | .info.params.Profile[0].index) // empty')" || now=""
          [ "$now" != "$want" ] || break
          sleep 0.1
        done
        if [ "$now" = "$want" ]; then
          profile="$want"
          # WirePlumber then picks the output, which sets its switches and volume.
          sleep 0.3
          info "profile of $KEY: ${ label cardprofile "${VAL[cardprofile]}"; }"
        else
          info "warning: could not turn on the profile \"${VAL[cardprofile]#name:}\" of $KEY"
        fi
      fi
    fi
    # Already off, or no off profile: nothing to restore.
    if [ -n "$off" ] && [ -n "$profile" ] && [ "$profile" != "$off" ]; then
      PW_PROFILE="$profile"
      MIXER_STATE="$(mktemp)" || die "cannot save the mixer state of $KEY"
      alsactl -f "$MIXER_STATE" store "$CARD_INDEX" 2>/dev/null || {
        rm -f "$MIXER_STATE"
        MIXER_STATE=""
      }
      wpctl set-profile "$PW_DEVICE" "$off"
    fi
  fi

  # PipeWire closes the device asynchronously.
  pcms="/dev/snd/pcmC${CARD_INDEX}D${KEY#*,}p"
  for _ in $(seq 30); do
    if ! fuser -s "$pcms" 2>/dev/null; then
      free=1
      break
    fi
    sleep 0.1
  done
  if [ "$free" = 0 ]; then
    info "$KEY is in use by:"
    fuser -v "$pcms" 2>&1 | tail -n +2 >&2 || true
    die "close those programs and try again"
  fi
  if [ -n "$MIXER_STATE" ]; then
    alsactl -f "$MIXER_STATE" restore "$CARD_INDEX" 2>/dev/null ||
      info "warning: could not set the volume of $KEY back; if there is no sound, unmute it in alsamixer -c $CARD_INDEX"
    rm -f "$MIXER_STATE"
    MIXER_STATE=""
  fi
  [ "${VAL[volume]}" = desktop ] || set_volume "${VAL[volume]}"
}

# PERCENT: its level in dB on PipeWire's volume scale (cubic), e.g. "-18.1".
declare -A VOLUME_DB=()
volume_db() {
  [ -n "${VOLUME_DB[$1]:-}" ] || VOLUME_DB[$1]="$(awk -v p="$1" 'BEGIN { printf "%.1f", 60 * log(p / 100) / log(10) }')"
  echo "${VOLUME_DB[$1]}"
}

# Sets the card to PERCENT of full volume on PipeWire's scale. The playback controls
# which are on (or have no switch) go to 0 dB, and Master takes the level, or the
# first of them if there is no Master. Muted controls stay muted: also the inputs
# that HDA cards can mix into the output, such as Mic.
set_volume() {
  local db re="^Simple mixer control '(.*)',([0-9]+)$" line control info controls=() level
  db="${ volume_db "$1"; }"
  while IFS= read -r line; do
    [[ $line =~ $re ]] || continue
    control="${BASH_REMATCH[1]},${BASH_REMATCH[2]}"
    info="$(amixer -c "$CARD_INDEX" sget "$control" 2>/dev/null)" || continue
    grep -Eq '^ +Capabilities:.* pvolume( |$)' <<<"$info" || continue
    ! grep -Eq '^ +[^:]+: Playback .*\[off\]' <<<"$info" || continue
    controls+=("$control")
  done < <(amixer -c "$CARD_INDEX" scontrols 2>/dev/null)
  if [ "${#controls[@]}" = 0 ]; then
    info "warning: $KEY has no volume control that is on; set its volume on the device"
    return 0
  fi
  level="${controls[0]}"
  for control in "${controls[@]}"; do
    [ "$control" != Master,0 ] || level="$control"
  done
  for control in "${controls[@]}"; do
    if [ "$control" = "$level" ]; then
      amixer -q -c "$CARD_INDEX" -- sset "$control" "${db}dB" 2>/dev/null ||
        info "warning: could not set the volume of $KEY with ${control%,0}"
    else
      amixer -q -c "$CARD_INDEX" -- sset "$control" 0dB 2>/dev/null || true
    fi
  done
  info "volume of $KEY: $1% ($db dB)"
}

# Looks the card up again by name: after a PipeWire restart, its old id can
# belong to another object.
# shellcheck disable=SC2329 # called by cleanup
give_card_back() {
  local id=""
  [ -n "$PW_PROFILE" ] || return 0
  if [ -n "$PW_NAME" ]; then
    id="$(pw-dump 2>/dev/null | jq -r --arg n "$PW_NAME" 'first(.[]
      | select(.type == "PipeWire:Interface:Device" and .info.props["device.name"] == $n)
      | .id) // empty')" || id=""
  fi
  if [ -z "$id" ] || ! wpctl set-profile "$id" "$PW_PROFILE" 2>/dev/null; then
    info "could not give $KEY back to PipeWire; turn it on in pavucontrol -> Configuration"
  fi
  PW_PROFILE=""
}

# shellcheck disable=SC2329 # called from the EXIT trap
cleanup() {
  local status=$?
  estimate_stop
  # The cursor and line wrapping, which the menu turns off.
  ! have_terminal || printf '\e[?7h\e[?25h' >&2
  [ -z "$TMP" ] || rm -f "$TMP"
  [ -z "$MIXER_STATE" ] || rm -f "$MIXER_STATE"
  give_card_back
  [ -z "$TTY_STATE" ] || stty "$TTY_STATE" 2>/dev/null || true
  # With --hold, a failure stays readable until Enter.
  if [ -n "$HOLD" ] && [ -z "$NO_HOLD" ] && [ "$status" != 0 ] && have_terminal; then
    printf "osu-perf: stopped with status %s. Press Enter to close.\n" "$status" >&2
    read -r _ || true
  fi
}

# --- main -------------------------------------------------------------------

TMP="" # half-written framework.ini
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

init_profiles
load_profile
if have_terminal; then
  # Ctrl+Q closes at once, also with --hold.
  main_menu || {
    NO_HOLD=1
    die "nothing picked"
  }
  remember
else
  update_card_rates
  problem="${ problems; }"
  [ -z "$problem" ] || die "$problem"
fi
remember_profile
if [ -n "$TTY_STATE" ]; then stty "$TTY_STATE"; fi

build

for id in rate period video latecursor update keydelay pacing slots fresh deadline; do
  lock "$id" >/dev/null && continue
  if visible "$id" && is_number "${VAL[$id]}"; then
    export "${ENV_VAR[$id]}=${VAL[$id]}"
  else
    unset "${ENV_VAR[$id]}"
  fi
done
# The variable is a path, not the row's 1 or 0.
if ! lock framelog >/dev/null; then
  unset OSU_FRAMEWORK_FRAME_LOG
  # The live view needs it for the steps of osu.
  if visible framelog && [ "${VAL[framelog]}$LIVE_VIEW" != 0 ]; then
    if mkdir -p "${FRAME_LOG%/*}"; then
      export OSU_FRAMEWORK_FRAME_LOG="$FRAME_LOG"
    else
      info "no frame log: cannot create ${ tilde "${FRAME_LOG%/*}"; }"
    fi
  fi
fi
# The buffer: whole periods of the period which alsaforce forces.
if [ -z "${FIXED[periods]:-}" ]; then
  if [ -n "${ALSAFORCE_PERIOD:-}" ]; then
    export ALSAFORCE_BUFFER=$((VAL[periods] * ALSAFORCE_PERIOD))
  else
    unset ALSAFORCE_BUFFER
  fi
fi
if [ -n "$DRIVER" ]; then
  export __EGL_VENDOR_LIBRARY_FILENAMES="$DRIVER/share/glvnd/egl_vendor.d/50_mesa.json"
  export LIBGL_DRIVERS_PATH="$DRIVER/lib/dri" GBM_BACKENDS_PATH="$DRIVER/lib/gbm"
  # The Vulkan renderer of osu.
  printf -v VK_DRIVER_FILES '%s:' "$DRIVER"/share/vulkan/icd.d/*.json
  export VK_DRIVER_FILES="${VK_DRIVER_FILES%:}"
  # On X11, osu uses GLX, which has no variable for the path of its driver.
  [ "${ video; }" != x11 ] || export LD_LIBRARY_PATH="$DRIVER/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  info "using Mesa from Nix, as there is no /run/opengl-driver"
fi
if [ -n "$EGL_VENDOR_FILE" ]; then
  export __EGL_VENDOR_LIBRARY_FILENAMES="$EGL_VENDOR_FILE"
  info "using the patched Mesa (fixes: ${ mesa_fixes; })"
fi

KEY="${VAL[device]}"
period="${ALSAFORCE_PERIOD:+$ALSAFORCE_PERIOD frames}"
buffer="${ALSAFORCE_BUFFER:+$ALSAFORCE_BUFFER frames}"
if [ "$KEY" != skip ]; then
  settings="${ rate; } Hz, period ${period:-of osu}, buffer ${buffer:-of osu}"
  resolve_device
  set_osu_device
  take_card
  info "playing on $KEY ($BASS_NAME) at $settings; nothing else can use it until the game closes"
else
  settings="${ALSAFORCE_RATE:+, $ALSAFORCE_RATE Hz}${period:+, period $period}${buffer:+, buffer $buffer}"
  info "playing on the audio device selected in osu${settings:+ with ${settings#, }}"
fi
[ -z "${OSU_FRAMEWORK_MAXIMUM_FPS:-}" ] || info "updating at up to $OSU_FRAMEWORK_MAXIMUM_FPS Hz"
[ "${OSU_FRAMEWORK_KEY_DELAY:-0}" = 0 ] || info "registering key presses $OSU_FRAMEWORK_KEY_DELAY ms late, like stable"
[ "${OSU_FRAMEWORK_FRAME_PACING:-}" != 0 ] || info "frame pacing off"
[ -z "${OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS:-}" ] || info "at most $OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS frames per refresh"
[ "${OSU_FRAMEWORK_LATE_CURSOR:-}" != 1 ] || info "the cursor is drawn at the newest mouse position"
[ "${OSU_FRAMEWORK_FRAME_PACING_WAKE_UPDATE:-}" != 1 ] || info "a game update runs right before each shown frame"
[ "${OSU_FRAMEWORK_FRAME_PACING_DEADLINE:-}" != 1 ] || info "frame pacing uses the compositor's deadline if it reports one"
[ -z "${OSU_FRAMEWORK_FRAME_LOG:-}" ] || info "osu writes its frame log to ${ tilde "$OSU_FRAMEWORK_FRAME_LOG"; }"

run=("$ALSAFORCE" -- "$OSU_BIN" "$@")
if [ "${VAL[gamemode]}" = 1 ] && visible gamemode; then
  info "starting osu with gamemoderun"
  run=(gamemoderun "${run[@]}")
fi
if [ "${VAL[prefix]}" != none ]; then
  info "starting osu with the command prefix: ${VAL[prefix]#cmd:}"
  run=("$BASH" -c "${VAL[prefix]#cmd:} \"\$@\"" osu-perf-prefix "${run[@]}")
fi

# The live view takes over this terminal, so osu's output goes to a file. It starts before osu,
# which would hide the prompt for sudo's password.
live="" osu_log=""
if [ -n "$LIVE_VIEW" ]; then
  ready="$(mktemp)"
  record=()
  if mkdir -p "${LAST_SESSION%/*}" && touch "$LAST_SESSION"; then record=(--record "$LAST_SESSION"); fi
  env --default-signal=INT,QUIT "$DOCTOR" --live "${record[@]}" --ready "$ready" <&0 &
  live=$!
  while [ ! -s "$ready" ] && kill -0 "$live" 2>/dev/null; do sleep 0.1; done
  if [ -s "$ready" ]; then
    osu_log="${FRAME_LOG%/*}/osu-output.log"
    mkdir -p "${osu_log%/*}" && : >"$osu_log" || osu_log=/dev/null
  else
    live=""
    info "starting osu without the live view"
  fi
  rm -f "$ready"
fi

# Bash runs a trap only after a foreground command ends. `wait` returns at
# once on a trapped signal, so the signal goes on to the game and the loop
# waits until the game is gone before the EXIT trap gives the card back.
# A non-interactive bash starts background commands with SIGINT and SIGQUIT
# ignored, and the game would inherit that, so restore their default first.
if [ -n "$live" ]; then
  env --default-signal=INT,QUIT "${run[@]}" >>"$osu_log" 2>&1 </dev/null &
else
  env --default-signal=INT,QUIT "${run[@]}" &
fi
child=$!
trap 'kill -INT "$child" 2>/dev/null || true' INT
trap 'kill -TERM "$child" 2>/dev/null || true' TERM HUP
while kill -0 "$child" 2>/dev/null; do
  wait "$child" || true
done
status=0
wait "$child" || status=$?
if [ -n "$live" ]; then
  # The card is free while the user still looks at the panel.
  give_card_back 2>>"$osu_log"
  while kill -0 "$live" 2>/dev/null; do
    wait "$live" || true
  done
  [ "${#record[@]}" = 0 ] || info "the session is in ${ tilde "$LAST_SESSION"; } until the next one. To see it again: osu-perf doctor --live FILE"
  if [ "$status" != 0 ]; then
    info "the end of osu's output, from ${ tilde "$osu_log"; }:"
    tail -n 15 "$osu_log" >&2 || true
  fi
fi
exit "$status"
