# Usage: osu-perf [OSU ARGS...]
#        osu-perf doctor [--pid PID]
#
# Shows on one screen (gum) how to build osu and its latency settings, builds
# osu with the system's nix from the flake $SELF_FLAKE (set by the package, or
# another one picked on the screen), and runs it. The runtime part: points osu at
# the picked ALSA playback device, takes its card from PipeWire, and runs osu
# with alsaforce ($ALSAFORCE), which forces the sample rate, period and buffer on
# the device. The card goes back to PipeWire when the game exits.
#
# These variables fix their setting:
#   OSU_PERF_LAUNCHER_CARD=ID[,DEV]  (e.g. DX1 or DX1,0; skip to not set one)
#   ALSAFORCE_RATE=HZ                (e.g. 192000)
#   ALSAFORCE_PERIOD=FRAMES          (e.g. 64)
#   ALSAFORCE_BUFFER=FRAMES          (e.g. 128)
#   OSU_FRAMEWORK_MAXIMUM_FPS=HZ     (e.g. 2000)
#   OSU_FRAMEWORK_FRAME_PACING=1|0
#   OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS=1..8
#   OSU_PERF_LAUNCHER_GAMEMODE=1|0   (1: start osu with gamemoderun)
# Without a terminal, the remembered picks are used: osu gets built with them
# (the log goes to the state directory), and the audio device must be
# remembered (or set) and plugged in.

case "${1:-}" in
  doctor)
    shift
    exec "$DOCTOR" "$@"
    ;;
  -h | --help)
    echo "usage: osu-perf [OSU ARGS...]     pick the build and settings, then build and run osu"
    echo "       osu-perf doctor [--pid PID] check the system and a running osu for latency settings"
    exit 0
    ;;
esac

# The directory and the card file keep the launcher's old names, so earlier picks stay.
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher"
# osu's own sample rate, period and buffer (in ms), osu-framework's update
# rate, and the most frames per refresh of its frame pacing. They stay when the
# variables are not set.
DEFAULT_RATE=44100
DEFAULT_PERIOD_MS=10
DEFAULT_BUFFER_MS=20
DEFAULT_UPDATE_RATE=1000
DEFAULT_PACING_SLOTS=8
# osu-framework keeps its settings, the audio device among them, here.
FRAMEWORK_INI="${XDG_DATA_HOME:-$HOME/.local/share}/osu/framework.ini"

info() { printf 'osu-perf: %s\n' "$*" >&2; }
die() {
  info "$*"
  exit 1
}

have_terminal() { [ -t 0 ] && [ -t 2 ]; }

# A desktop notification, for starts without a terminal.
notify() {
  if command -v notify-send >/dev/null; then notify-send -a osu-perf "$@" || true; fi
}

# --- sound cards ------------------------------------------------------------

# One line per playback device, tab-separated:
# "<card id>,<device>  <card number>  <BASS device name>".
# BASS names a device "<card name>: <pcm name>", the bracketed parts of:
#   card 3: DX1 [DX1], device 0: USB Audio [USB Audio]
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

BUILD_IDS=(recipes osu osu_src fw_src mesa nixpkgs)
RUNTIME_IDS=(device rate period buffer update pacing slots gamemode)
IDS=("${BUILD_IDS[@]}" "${RUNTIME_IDS[@]}")
declare -A TITLE=(
  [recipes]="Recipes" [osu]="osu" [osu_src]="osu source" [fw_src]="Framework source"
  [mesa]="Mesa fix" [nixpkgs]="nixpkgs"
  [device]="Audio device" [rate]="Sample rate" [period]="Period size" [buffer]="Buffer size"
  [update]="Update rate" [pacing]="Frame pacing" [slots]="Frames per refresh" [gamemode]="Gamemode"
)
declare -A WHAT=(
  [recipes]="recipes" [osu]="osu build" [osu_src]="osu source" [fw_src]="framework source"
  [mesa]="Mesa fix" [nixpkgs]="nixpkgs"
  [device]="audio device" [rate]="sample rate" [period]="period size" [buffer]="buffer size"
  [update]="update rate" [pacing]="frame pacing" [slots]="frames per refresh" [gamemode]="gamemode"
)
# The variables which fix a setting. The build settings have none.
declare -A ENV_VAR=(
  [device]=OSU_PERF_LAUNCHER_CARD [rate]=ALSAFORCE_RATE [period]=ALSAFORCE_PERIOD
  [buffer]=ALSAFORCE_BUFFER [update]=OSU_FRAMEWORK_MAXIMUM_FPS [pacing]=OSU_FRAMEWORK_FRAME_PACING
  [slots]=OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS [gamemode]=OSU_PERF_LAUNCHER_GAMEMODE
)
# The files of the remembered picks.
declare -A FILE=(
  [recipes]=recipes [osu]=osu [osu_src]=osu-source [fw_src]=framework-source
  [mesa]=mesa-fix [nixpkgs]=nixpkgs
  [device]=soundcard [rate]=rate [period]=period [buffer]=buffer
  [update]=update-rate [pacing]=frame-pacing [slots]=pacing-slots [gamemode]=gamemode
)
# The values which can be typed in. Values outside these ranges fail in the
# driver or crackle loudly.
declare -A RANGE=(
  [rate]="8000..384000 Hz" [period]="8..8192 frames" [buffer]="16..65536 frames"
  [update]="60..10000 Hz" [slots]="1..8"
)
declare -A HELP=(
  [recipes]="The flake with the build recipes (flake.nix): its osu, framework and nixpkgs inputs are the \"locked\" choices below.
built-in is the flake this launcher came from; GitHub is its latest version; a local checkout is for working on the recipes."
  [osu]="The patched build compiles osu and osu-framework from the branches with the latency patches (1-2 minutes after a change).
It has no online functionality. The release is the stock osu!lazer, for comparison: only the audio settings apply to it."
  [osu_src]="Where the osu code comes from. GitHub latest builds the newest commit of the branch in flake.lock, without a relock.
A local clone builds a branch of it as committed; its working tree also takes uncommitted changes of tracked files.
For the release, GitHub latest is the newest release."
  [fw_src]="Where the osu-framework code comes from, as for osu."
  [mesa]="Patched Mesa against stutters with direct scanout on AMD (see PERF_RESEARCH.md). Building it takes 5-20 minutes.
pinned builds it from a pinned nixpkgs, so it rebuilds rarely, but it is not the Mesa of the system: if they drift too far
apart (libdrm, LLVM), osu can fail to start or fall back to software rendering. system builds it from the nixpkgs row below,
so it matches, but rebuilds after Mesa updates."
  [nixpkgs]="system uses the system's nixpkgs (the flake registry entry \"nixpkgs\"), so osu shares libraries with the system
and needs fewer downloads and builds. locked uses the one in the recipes' flake.lock."
  [device]="A picked card is set as osu's output device before it starts, and PipeWire lets go of the card while osu runs.
Nothing else can play on it until the game closes."
  [rate]="A higher rate makes a period of the same number of frames shorter, but the gain is small at best and depends on the card.
A rate the card does not support falls back to another one, which can be worse
(\`osu-perf doctor\` shows the rate the card got while osu runs). If unsure, leave it unset."
  [period]="The game writes audio once per period. Shorter periods give it less time to write the next one.
The latency comes from the buffer."
  [buffer]="Smaller buffers play hit sounds sooner, but too small ones crackle or pop, sometimes only under CPU load
and as rarely as once a minute or two: play a few full maps before you keep one. Most cards need at least 2 periods."
  [update]="Higher rates make input wait less for the next frame, at the cost of more CPU and GPU time.
With a frame limiter of Unlimited, or a limit at or above this rate, each frame is also drawn right away.
Only the patched build reads it."
  [pacing]="On, osu draws one frame per refresh and finishes it just before the compositor shows it.
Only on Wayland with OpenGL and without VSync; other setups draw as if it were off.
Only the patched build reads it."
  [slots]="The most frames the frame pacing draws per refresh.
With a compositor which renders late and backs that up with VRR, pick 1: more only costs power.
Otherwise leave it unset: extra frames make a late frame cost less."
  [gamemode]="gamemoded applies the settings of its config while osu runs, for example the CPU governor and the GPU performance level.
Its renice and ioprio settings also apply to osu."
)

declare -A VAL=() ORIGIN=() FIXED=()

# The regex comes first: shell arithmetic runs code hidden in other text.
check() {
  local v="$2"
  case "$1" in
    recipes) [[ $v == self || $v == github || $v == local:/* ]] ;;
    osu) [[ $v == source || $v == release ]] ;;
    osu_src | fw_src) [[ $v == github || $v == locked || $v =~ ^branch:/.+@[^@]+$ || $v == tree:/* ]] ;;
    mesa) [[ $v == off || $v == pinned || $v == system ]] ;;
    nixpkgs) [[ $v == system || $v == locked ]] ;;
    device) [ "$v" = skip ] || [ -n "${DEVICE_NAME[$v]+x}" ] ;;
    pacing | gamemode) [[ $v =~ ^[01]$ ]] ;;
    *)
      [ "$v" = unset ] && return 0
      case "$1" in
        rate) [[ $v =~ ^[1-9][0-9]{3,5}$ ]] && [ "$v" -ge 8000 ] && [ "$v" -le 384000 ] ;;
        period) [[ $v =~ ^[1-9][0-9]{0,3}$ ]] && [ "$v" -ge 8 ] && [ "$v" -le 8192 ] ;;
        buffer) [[ $v =~ ^[1-9][0-9]{1,4}$ ]] && [ "$v" -ge 16 ] && [ "$v" -le 65536 ] ;;
        update) [[ $v =~ ^[1-9][0-9]{1,4}$ ]] && [ "$v" -ge 60 ] && [ "$v" -le 10000 ] ;;
        slots) [[ $v =~ ^[1-8]$ ]] ;;
        *) false ;;
      esac
      ;;
  esac
}

is_number() { [ -n "$1" ] && [ "$1" != unset ]; }
rate() { if is_number "${VAL[rate]}"; then echo "${VAL[rate]}"; else echo "$DEFAULT_RATE"; fi; }

# Whether the setting applies with the other picks.
visible() {
  case "$1" in
    fw_src) [ "${VAL[osu]}" = source ] ;;
    # With osu's 10 ms period, osu's own buffer is the smallest that fits.
    buffer) is_number "${VAL[period]}" ;;
    slots) [ "${VAL[pacing]}" != 0 ] ;;
    *) true ;;
  esac
}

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

# Without a picked buffer, a buffer of two periods: most cards need at least that many.
default_buffer() {
  [ "${ORIGIN[buffer]}" = default ] || return 0
  if is_number "${VAL[period]}"; then VAL[buffer]=$((VAL[period] * 2)); else VAL[buffer]="unset"; fi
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
      if [ "$id" != device ] && ! check "$id" "$v"; then
        die "$var=$v is not a ${WHAT[$id]} in ${RANGE[$id]:-1|0}"
      fi
      VAL[$id]="$v" ORIGIN[$id]=env
      continue
    fi
    [ -r "$STATE/${FILE[$id]}" ] || continue
    read -r v <"$STATE/${FILE[$id]}" || true
    case "$id" in
      device) v="${v/ /,}" ;;                # "<card id> <device>" in the file
      *) [ "$v" != default ] || v="unset" ;; # its name in earlier versions
    esac
    # A remembered card which is not plugged in stays: the menu shows it.
    if [ "$id" = device ] && [ -n "$v" ] || check "$id" "$v"; then
      VAL[$id]="$v" ORIGIN[$id]=remembered
    elif [ -n "$v" ]; then
      info "ignoring the remembered ${WHAT[$id]} \"$v\": not valid"
    fi
  done

  for id in "${IDS[@]}"; do
    [ "${ORIGIN[$id]}" = default ] || continue
    case "$id" in
      recipes) VAL[$id]=self ;;
      osu) VAL[$id]=source ;;
      osu_src | fw_src) VAL[$id]=locked ;;
      mesa) VAL[$id]=off ;;
      nixpkgs) VAL[$id]=system ;;
      device)
        have_terminal ||
          die "no remembered audio device: start osu-perf once from a terminal, or set OSU_PERF_LAUNCHER_CARD"
        VAL[$id]=skip
        ;;
      # Unset, the patched osu-framework turns it on.
      pacing) if have_terminal; then VAL[$id]=1; else VAL[$id]=""; fi ;;
      gamemode) if have_terminal; then VAL[$id]=1; else VAL[$id]=0; fi ;;
      *) VAL[$id]="unset" ;;
    esac
  done
  # Without a terminal, a buffer which is neither set nor remembered stays osu's.
  ! have_terminal || default_buffer

  # The gamemoderun of the system must match the gamemoded which it runs.
  if [[ ${LD_PRELOAD:-} == *libgamemodeauto* ]]; then
    VAL[gamemode]=0 FIXED[gamemode]="on already: the launcher runs under gamemoderun"
  elif ! command -v gamemoderun >/dev/null; then
    VAL[gamemode]=0 FIXED[gamemode]="gamemoderun not found (on NixOS: programs.gamemode.enable)"
  fi
}

# ms FRAMES RATE: prints the length in ms, e.g. "1.33 ms".
ms() {
  local cms=$((($1 * 100000 + $2 / 2) / $2)) # hundredths of a ms, rounded
  printf '%d.%02d ms' "$((cms / 100))" "$((cms % 100))"
}

# A path with ~ for the home directory.
tilde() { if [[ $1 == "$HOME"/* ]]; then echo "~${1#"$HOME"}"; else echo "$1"; fi; }

# How the screen shows value V: "on" and "off" for 1 and 0, short paths.
label() {
  case "$1:$2" in
    recipes:self) echo built-in ;;
    recipes:github) echo GitHub ;;
    recipes:local:*) tilde "${2#local:}" ;;
    *_src:github) echo "GitHub latest" ;;
    *_src:branch:*)
      local v="${2#branch:}"
      echo "$(tilde "${v%@*}") @ ${v##*@}"
      ;;
    *_src:tree:*) echo "$(tilde "${2#tree:}") (working tree)" ;;
    pacing:1 | gamemode:1) echo on ;;
    pacing:0 | gamemode:0) echo off ;;
    *:) echo - ;;
    *) echo "$2" ;;
  esac
}

# describe ID V: a line about V, or about osu's own value for "unset".
describe() {
  local id="$1" v="$2"
  frames() { echo "$1 frames = $(ms "$1" "$(rate)") at $(rate) Hz"; }
  case "$id:$v" in
    recipes:self) echo "the flake this launcher came from" ;;
    recipes:github) echo "$UPSTREAM_FLAKE, latest" ;;
    recipes:local:*) echo "local checkout, uncommitted changes included" ;;
    recipes:"<local>") echo "a local checkout…" ;;
    osu:source) echo "patched, built from source" ;;
    osu:release) echo "the stock release" ;;
    osu_src:branch:* | osu_src:tree:*) [ "${VAL[osu]}" = source ] || {
      echo "for the patched build only: the release uses the commit in flake.lock"; return
    } ;;&
    *_src:github) echo "the newest commit of the branch in flake.lock" ;;
    *_src:locked) echo "the commit in flake.lock" ;;
    *_src:branch:*) echo "a branch of a local clone, as committed" ;;
    *_src:tree:*) echo "a local clone with its uncommitted changes" ;;
    *_src:"<branch>") echo "a branch of a local clone…" ;;
    *_src:"<tree>") echo "the working tree of a local clone…" ;;
    mesa:off) echo "the system's Mesa" ;;
    mesa:pinned) echo "patched, from the pinned nixpkgs: rebuilds rarely, can mismatch the system" ;;
    mesa:system) echo "patched, from the nixpkgs below: matches the system, rebuilds after Mesa updates" ;;
    nixpkgs:system) echo "the system's: shares libraries with it" ;;
    nixpkgs:locked) echo "the recipes' flake.lock" ;;
    device:skip) echo "keep the device selected in osu" ;;
    device:*) echo "${DEVICE_NAME[$v]:-not plugged in}" ;;
    rate:unset) echo "osu's $DEFAULT_RATE Hz" ;;
    rate:*) echo "Hz" ;;
    period:unset) echo "osu's $DEFAULT_PERIOD_MS ms" ;;
    period:*) frames "$v" ;;
    buffer:unset) echo "osu's $DEFAULT_BUFFER_MS ms, whatever the period" ;;
    buffer:*)
      if [ $((v % VAL[period])) = 0 ]; then
        echo "$(frames "$v"), $((v / VAL[period])) periods"
      else
        echo "$(frames "$v"), not a whole number of periods"
      fi
      ;;
    # Input arrives at a random time, so it waits half a frame on average for the next one.
    update:unset) echo "osu's $DEFAULT_UPDATE_RATE $(describe update "$DEFAULT_UPDATE_RATE")" ;;
    update:*) echo "Hz: input waits $(ms 1 $((v * 2))) on average, $(ms 1 "$v") at most" ;;
    pacing:1) echo "the shown frame is the newest it can be" ;;
    pacing:0) echo "frames as fast as the frame limiter allows" ;;
    pacing:*) echo "osu-framework's default (on)" ;;
    slots:unset) echo "as many as the frame limiter allows, up to $DEFAULT_PACING_SLOTS. Recommended without VRR" ;;
    slots:1) echo "no backups. Recommended with VRR" ;;
    slots:*) echo "at most $v times the refresh rate (so a late frame costs 1/$v of a refresh)" ;;
    gamemode:1) echo "start osu with gamemoderun" ;;
    gamemode:*) echo "start osu without it" ;;
  esac
}

# rank ID V: a number which is higher for better values.
rank() {
  case "$1" in
    # Shorter is better: minus the length in µs at the picked sample rate.
    period | buffer) echo "$((-$2 * 1000000 / $(rate)))" ;;
    # Fewer first: with VRR, a late frame without a backup only delays the refresh.
    slots) echo "$((-$2))" ;;
    *) echo "$2" ;;
  esac
}

# choices ID: one "<key>" per line, best first. For numbers: "unset" (osu's
# own value), the usual values better than it, and the current value. Keys in
# <> ask for more on the screen.
choices() {
  local id="$1" default values=() v r default_rank current
  case "$id" in
    recipes)
      printf '%s\n' self github
      [[ ${VAL[recipes]} != local:* ]] || echo "${VAL[recipes]}"
      echo "<local>"
      return
      ;;
    osu) printf '%s\n' source release ;;
    osu_src | fw_src)
      printf '%s\n' github locked
      # The release comes from GitHub only.
      [ "$id:${VAL[osu]}" != osu_src:release ] || return 0
      [[ ${VAL[$id]} != branch:* && ${VAL[$id]} != tree:* ]] || echo "${VAL[$id]}"
      printf '%s\n' "<branch>" "<tree>"
      ;;
    mesa) printf '%s\n' off pinned system ;;
    nixpkgs) printf '%s\n' system locked ;;
    device)
      printf '%s\n' "${DEVICE_KEYS[@]}"
      check device "${VAL[device]}" || echo "${VAL[device]}"
      echo skip
      ;;
    pacing | gamemode) printf '%s\n' 1 0 ;;
  esac
  case "$id" in
    rate) default=$DEFAULT_RATE values=(192000 96000 48000) ;;
    period) default=$(($(rate) * DEFAULT_PERIOD_MS / 1000)) values=(16 32 64 128 256 512 1024) ;;
    buffer)
      default=$(($(rate) * DEFAULT_BUFFER_MS / 1000))
      values=($((VAL[period] * 2)) $((VAL[period] * 3)) $((VAL[period] * 4)))
      ;;
    update) default=$DEFAULT_UPDATE_RATE values=(2000 1500) ;;
    slots) default=$DEFAULT_PACING_SLOTS values=(1 2 3 4) ;;
    *) return 0 ;;
  esac
  current="${VAL[$id]/#unset/}"
  default_rank="$(rank "$id" "$default")"
  for v in "${values[@]}" "$default" "$current"; do
    if [ -z "$v" ] || ! check "$id" "$v"; then continue; fi
    r="$(rank "$id" "$v")"
    [ "$v" = "$default" ] || [ "$v" = "$current" ] || [ "$r" -gt "$default_rank" ] || continue
    printf '%s %s\n' "$r" "$v"
  done | sort -k1,1nr -k2,2n -u | while read -r _ v; do
    if [ "$v" = "$default" ]; then echo unset; else echo "$v"; fi
  done
}

# Picks which keep the launch from going ahead.
problems() {
  local key="${VAL[device]}" id path
  if [ "$key" != skip ] && [ -z "${DEVICE_NAME[$key]+x}" ]; then
    echo "no playback device $key (see aplay -l); pick another one"
  fi
  for id in recipes osu_src fw_src; do
    visible "$id" && [ "$id:${VAL[osu]}" != osu_src:release ] || continue
    path="$(clone_path "${VAL[$id]}")" || continue
    [ -d "$path" ] || echo "${TITLE[$id]}: $(tilde "$path") does not exist"
  done
}

# Writes the picks which differ from the remembered ones. Untouched defaults
# stay unwritten, except the two which a launch without a terminal would not get
# the same way: the device (else it fails) and the buffer that follows the period.
remember() {
  local id v old
  for id in "${IDS[@]}"; do
    v="${VAL[$id]}"
    visible "$id" && ! lock "$id" >/dev/null && [ -n "$v" ] || continue
    [ "${ORIGIN[$id]}" != default ] || [ "$id" = device ] || [ "$id" = buffer ] || continue
    [ "$id" != device ] || v="${v/,/ }"
    old=""
    if [ -r "$STATE/${FILE[$id]}" ]; then read -r old <"$STATE/${FILE[$id]}" || true; fi
    [ "$v" != "$old" ] || continue
    mkdir -p "$STATE"
    printf '%s\n' "$v" >"$STATE/${FILE[$id]}"
    info "remembered your ${WHAT[$id]}: $(label "$id" "$v")"
  done
}

# The local path in a recipes or source value; fails for other values.
clone_path() {
  case "$1" in
    local:*) echo "${1#local:}" ;;
    tree:*) echo "${1#tree:}" ;;
    branch:*)
      local v="${1#branch:}"
      echo "${v%@*}"
      ;;
    *) return 1 ;;
  esac
}

# --- the screen ---------------------------------------------------------------

STATUS=""

# choose HEADER SELECTED LABEL KEY [LABEL KEY]... -> PICKED (a KEY).
# Fails on Esc. The cursor starts on the item labelled SELECTED.
# gum splits --selected at commas, so labels show "‚" (U+201A) in their place.
choose() {
  local header="$1" selected="${2//,/‚}" items=()
  shift 2
  while [ "$#" -ge 2 ]; do
    items+=("${1//,/‚}"$'\t'"$2")
    shift 2
  done
  PICKED="$(gum choose --label-delimiter=$'\t' --header="$header" --selected="$selected" \
    --height="${#items[@]}" --cursor="› " -- "${items[@]}")"
}

# Lines "<label>  <description>", labels padded to one width: lines_for ID KEY... -> LINES_OUT.
lines_for() {
  local id="$1" k width=0
  shift
  for k in "$@"; do
    [[ $k == "<"* ]] && continue
    k="$(label "$id" "$k")"
    [ "${#k}" -le "$width" ] || width="${#k}"
  done
  LINES_OUT=()
  for k in "$@"; do
    if [[ $k == "<"* ]]; then
      LINES_OUT+=("$(describe "$id" "$k")")
    else
      LINES_OUT+=("$(printf '%-*s  %s' "$width" "$(label "$id" "$k")" "$(describe "$id" "$k")")")
    fi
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
    STATUS="$(tilde "$path") is not a git clone"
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
    STATUS="$(tilde "$1") has no branches"
    return 1
  }
  for b in "${branches[@]}"; do args+=("$b" "$b"); done
  choose "Branch of $(tilde "$1"), newest first" "$2" "${args[@]}"
}

# Lets the user pick a value for ID; Esc keeps the old one.
edit() {
  local id="$1" keys=() args=() i current="" typed what path kind
  if lock "$id" >/dev/null; then
    STATUS="${TITLE[$id]}: $(lock "$id")"
    return
  fi
  mapfile -t keys < <(choices "$id")
  lines_for "$id" "${keys[@]}"
  for i in "${!keys[@]}"; do
    args+=("${LINES_OUT[i]}" "${keys[i]}")
    [ "${keys[i]}" != "${VAL[$id]}" ] || current="${LINES_OUT[i]}"
  done
  [ -z "${RANGE[$id]:-}" ] || args+=("type a value (${RANGE[$id]})" "<typed>")
  choose "${TITLE[$id]}"$'\n\n'"${HELP[$id]}"$'\n' "$current" "${args[@]}" || return 0
  case "$id:$PICKED" in
    *:"<typed>")
      typed="$(gum input --header="${TITLE[$id]} (${RANGE[$id]})" --value="${VAL[$id]/#unset/}")" || return 0
      if ! check "$id" "$typed"; then
        STATUS="\"$typed\" is not a ${WHAT[$id]} in ${RANGE[$id]}"
        return
      fi
      PICKED="$typed"
      ;;
    recipes:"<local>")
      ask_clone "osu-perf-launcher" recipes-clone || return 0
      PICKED="local:$PICKED"
      ;;
    *_src:"<"*)
      kind="$PICKED"
      if [ "$id" = osu_src ]; then what=osu; else what=osu-framework; fi
      ask_clone "$what" "${FILE[$id]}-clone" || return 0
      path="$PICKED"
      if [ "$kind" = "<tree>" ]; then
        PICKED="tree:$path"
      else
        # The cursor starts on the current branch, if it is of the same clone.
        typed=""
        [[ ${VAL[$id]} != "branch:$path@"* ]] || typed="${VAL[$id]##*@}"
        ask_branch "$path" "$typed" || return 0
        PICKED="branch:$path@$PICKED"
      fi
      ;;
  esac
  VAL[$id]="$PICKED" ORIGIN[$id]=remembered
  [ "$id" != period ] || default_buffer
}

# Shows all settings until the user picks Launch; fails on Esc.
# The cursor starts on Launch, so Enter builds and starts osu with the remembered picks.
main_menu() {
  local id other section=() args=() width=0 line selected="▶ Launch osu" header problem
  while :; do
    args=()
    for id in "${IDS[@]}"; do
      # Each section gets its own width, so long clone paths do not push the runtime values aside.
      case "$id" in
        recipes) args+=("── Build ──" section) section=("${BUILD_IDS[@]}") ;;
        device) args+=("── Runtime ──" section) section=("${RUNTIME_IDS[@]}") ;;
      esac
      if [ "$id" = recipes ] || [ "$id" = device ]; then
        width=0
        for other in "${section[@]}"; do
          line="$(label "$other" "${VAL[$other]}")"
          [ "${#line}" -le "$width" ] || width="${#line}"
        done
      fi
      visible "$id" || continue
      line="$(printf '%-19s %-*s  %s' "${TITLE[$id]}" "$width" "$(label "$id" "${VAL[$id]}")" \
        "$(describe "$id" "${VAL[$id]}")")"
      if lock "$id" >/dev/null; then line+="  (fixed: $(lock "$id"))"; fi
      args+=("$line" "$id")
      [ "$id" != "${PICKED:-}" ] || selected="$line"
    done
    args+=("▶ Launch osu" launch)
    header="osu-perf: Enter changes a setting or builds and launches osu, Esc quits."
    [ -z "$STATUS" ] || header+=$'\n'"$STATUS"
    STATUS=""
    choose "$header"$'\n' "$selected" "${args[@]}" || return 1
    case "$PICKED" in
      launch)
        problem="$(problems)"
        [ -n "$problem" ] || return 0
        STATUS="$problem"
        selected="▶ Launch osu"
        ;;
      section) ;;
      *)
        id="$PICKED"
        edit "$id"
        PICKED="$id"
        ;;
    esac
  done
}

# --- the build --------------------------------------------------------------

# The flake ref of the picked recipes.
recipes_ref() {
  case "${VAL[recipes]}" in
    self) echo "$SELF_FLAKE" ;;
    github) echo "$UPSTREAM_FLAKE" ;;
    # git+file takes uncommitted changes of tracked files too.
    local:*) echo "git+file://${VAL[recipes]#local:}" ;;
  esac
}

# The latest version of a flake input: its unlocked ref in flake.lock, e.g.
# github:rszyma/osu/llm-perf-patches.
latest_ref() {
  nix flake metadata --json "$RECIPES" |
    jq -r --arg n "$1" '.locks.nodes[.locks.nodes[.locks.root].inputs[$n]].original
      | if .type == "github" then "github:\(.owner)/\(.repo)\(if .ref then "/" + .ref else "" end)"
        elif .url then .url else empty end'
}

# Adds the --override-input of source ID for flake input INPUT to OVERRIDES.
override_source() {
  local id="$1" input="$2" v="${VAL[$1]}" ref
  case "$v" in
    locked) return 0 ;;
    github)
      ref="$(latest_ref "$input")"
      [ -n "$ref" ] || die "cannot find where $input comes from in the recipes' flake.lock"
      # Fetch the branch's newest commit, not one cached in the last hour.
      OVERRIDES+=(--override-input "$input" "$ref" --option tarball-ttl 0)
      ;;
    branch:*)
      v="${v#branch:}"
      OVERRIDES+=(--override-input "$input" "git+file://${v%@*}?ref=${v##*@}")
      ;;
    tree:*) OVERRIDES+=(--override-input "$input" "git+file://${v#tree:}") ;;
  esac
}

# Builds the picked osu (and Mesa) -> OSU_BIN, EGL_VENDOR_FILE.
# The state directory keeps GC roots of the build, so a garbage collection
# keeps the osu which was played last.
build() {
  local installables=() out paths=() builder status
  command -v nix >/dev/null || die "nix not found: osu-perf builds osu with the system's nix"
  RECIPES="$(recipes_ref)"
  OVERRIDES=()
  [ "${VAL[nixpkgs]}" != system ] || OVERRIDES+=(--override-input nixpkgs nixpkgs)
  if [ "${VAL[osu]}" = source ]; then
    installables+=("$RECIPES#osu-source^out")
    override_source osu_src osu-with-patches
    override_source fw_src osu-framework-with-patches
  else
    installables+=("$RECIPES#osu-release^out")
    # The release comes from GitHub only: a local clone of osu is for the patched build.
    [ "${VAL[osu_src]}" != github ] || override_source osu_src lazer-tracking
  fi
  [ "${VAL[mesa]}" = off ] || installables+=("$RECIPES#mesa-fix-${VAL[mesa]}^out")

  mkdir -p "$STATE"
  local cmd=(nix build --print-out-paths --out-link "$STATE/gc-root" "${installables[@]}" "${OVERRIDES[@]}")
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
  OSU_BIN="${paths[0]}/bin/osu!"
  [ -x "$OSU_BIN" ] || die "the build has no bin/osu!: ${paths[0]}"
  EGL_VENDOR_FILE=""
  if [ "${VAL[mesa]}" = off ]; then
    rm -f "$STATE/gc-root-1"
  else
    EGL_VENDOR_FILE="${paths[1]}/share/glvnd/egl_vendor.d/50_mesa.json"
    [ -r "$EGL_VENDOR_FILE" ] || die "the patched Mesa has no $EGL_VENDOR_FILE"
  fi
}

# --- the device -------------------------------------------------------------

# KEY -> CARD_INDEX and BASS_NAME. Warns when an earlier device has the same
# BASS name: osu picks the first device with that name.
resolve_device() {
  local key idx name earlier=()
  CARD_INDEX="" BASS_NAME=""
  while IFS=$'\t' read -r key idx name; do
    if [ "$key" = "$KEY" ]; then
      CARD_INDEX="$idx" BASS_NAME="$name"
      break
    fi
    earlier+=("$name")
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

PW_DEVICE="" PW_NAME="" PW_PROFILE=""

take_card() {
  local dump="" off profile free=0 pcms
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
    # Already off, or no off profile: nothing to restore.
    if [ -n "$off" ] && [ -n "$profile" ] && [ "$profile" != "$off" ]; then
      PW_PROFILE="$profile"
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
  [ -z "$TMP" ] || rm -f "$TMP"
  give_card_back
}

# --- main -------------------------------------------------------------------

TMP="" # half-written framework.ini
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

load
if have_terminal; then
  main_menu || die "nothing picked"
  remember
else
  problem="$(problems)"
  [ -z "$problem" ] || die "$problem"
fi

build

for id in rate period buffer update pacing slots; do
  lock "$id" >/dev/null && continue
  if visible "$id" && is_number "${VAL[$id]}"; then
    export "${ENV_VAR[$id]}=${VAL[$id]}"
  else
    unset "${ENV_VAR[$id]}"
  fi
done
if [ -n "$EGL_VENDOR_FILE" ]; then
  export __EGL_VENDOR_LIBRARY_FILENAMES="$EGL_VENDOR_FILE"
  info "using the patched Mesa (${VAL[mesa]})"
fi

KEY="${VAL[device]}"
period="${ALSAFORCE_PERIOD:+$ALSAFORCE_PERIOD frames}"
buffer="${ALSAFORCE_BUFFER:+$ALSAFORCE_BUFFER frames}"
settings="$(rate) Hz, period ${period:-of osu}, buffer ${buffer:-of osu}"
if [ "$KEY" != skip ]; then
  resolve_device
  set_osu_device
  take_card
  info "playing on $KEY ($BASS_NAME) at $settings; nothing else can use it until the game closes"
else
  info "playing on the audio device selected in osu at $settings"
fi
[ -z "${OSU_FRAMEWORK_MAXIMUM_FPS:-}" ] || info "updating at up to $OSU_FRAMEWORK_MAXIMUM_FPS Hz"
[ "${OSU_FRAMEWORK_FRAME_PACING:-}" != 0 ] || info "frame pacing off"
[ -z "${OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS:-}" ] || info "at most $OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS frames per refresh"

run=("$ALSAFORCE" -- "$OSU_BIN" "$@")
if [ "${VAL[gamemode]}" = 1 ]; then
  info "starting osu with gamemoderun"
  run=(gamemoderun "${run[@]}")
fi

# Bash runs a trap only after a foreground command ends. `wait` returns at
# once on a trapped signal, so the signal goes on to the game and the loop
# waits until the game is gone before the EXIT trap gives the card back.
# A non-interactive bash starts background commands with SIGINT and SIGQUIT
# ignored, and the game would inherit that, so restore their default first.
env --default-signal=INT,QUIT "${run[@]}" &
child=$!
trap 'kill -INT "$child" 2>/dev/null || true' INT
trap 'kill -TERM "$child" 2>/dev/null || true' TERM HUP
while kill -0 "$child" 2>/dev/null; do
  wait "$child" || true
done
status=0
wait "$child" || status=$?
exit "$status"
