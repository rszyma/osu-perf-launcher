# Arguments: OSU [OSU ARGS...]. The package puts the wrapped osu command first.
# With `doctor` as the first OSU ARG, runs $DOCTOR instead (set by the package).
#
# Shows all settings on one screen (gum): an ALSA playback device, a sample rate,
# a period size, a buffer size, the update rate, frame pacing and gamemode.
# Then points osu at the device, takes its card from PipeWire, and runs the OSU
# command with alsaforce ($ALSAFORCE, set by the package), which forces the
# audio settings on the device. The card goes back to PipeWire when the game exits.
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
# Without a terminal, the remembered picks are used. The audio device must
# then be remembered (or set) and plugged in.

if [ "${2:-}" = doctor ]; then
  shift 2
  exec "$DOCTOR" "$@"
fi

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

info() { printf 'osu-perf-launcher: %s\n' "$*" >&2; }
die() {
  info "$*"
  exit 1
}

have_terminal() { [ -t 0 ] && [ -t 2 ]; }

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

IDS=(device rate period buffer update pacing slots gamemode)
declare -A TITLE=(
  [device]="Audio device" [rate]="Sample rate" [period]="Period size" [buffer]="Buffer size"
  [update]="Update rate" [pacing]="Frame pacing" [slots]="Frames per refresh" [gamemode]="Gamemode"
)
declare -A WHAT=(
  [device]="audio device" [rate]="sample rate" [period]="period size" [buffer]="buffer size"
  [update]="update rate" [pacing]="frame pacing" [slots]="frames per refresh" [gamemode]="gamemode"
)
declare -A ENV_VAR=(
  [device]=OSU_PERF_LAUNCHER_CARD [rate]=ALSAFORCE_RATE [period]=ALSAFORCE_PERIOD
  [buffer]=ALSAFORCE_BUFFER [update]=OSU_FRAMEWORK_MAXIMUM_FPS [pacing]=OSU_FRAMEWORK_FRAME_PACING
  [slots]=OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS [gamemode]=OSU_PERF_LAUNCHER_GAMEMODE
)
# The files of the remembered picks.
declare -A FILE=(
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
  [device]="A picked card is set as osu's output device before it starts, and PipeWire lets go of the card while osu runs.
Nothing else can play on it until the game closes."
  [rate]="A higher rate makes a period of the same number of frames shorter, but the gain is small at best and depends on the card.
A rate the card does not support falls back to another one, which can be worse
(\`doctor\` shows the rate the card got while osu runs). If unsure, leave it unset."
  [period]="The game writes audio once per period. Shorter periods give it less time to write the next one.
The latency comes from the buffer."
  [buffer]="Smaller buffers play hit sounds sooner, but too small ones crackle or pop, sometimes only under CPU load
and as rarely as once a minute or two: play a few full maps before you keep one. Most cards need at least 2 periods."
  [update]="Higher rates make input wait less for the next frame, at the cost of more CPU and GPU time.
With a frame limiter of Unlimited, or a limit at or above this rate, each frame is also drawn right away.
Only the patched osu-framework reads it."
  [pacing]="On, osu draws one frame per refresh and finishes it just before the compositor shows it.
Only on Wayland with OpenGL and without VSync; other setups draw as if it were off.
Only the patched osu-framework reads it."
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
  local id v
  for id in "${IDS[@]}"; do
    ORIGIN[$id]=default
    v="${!ENV_VAR[$id]:-}"
    if [ -n "$v" ]; then
      [ "$id" != device ] || [ "$v" = skip ] || [[ $v == *,* ]] || v="$v,0"
      if [ "$id" != device ] && ! check "$id" "$v"; then
        die "${ENV_VAR[$id]}=$v is not a ${WHAT[$id]} in ${RANGE[$id]:-1|0}"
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
      device)
        have_terminal ||
          die "no remembered audio device: start osu once from a terminal, or set OSU_PERF_LAUNCHER_CARD"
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

# How the screen shows value V: "on" and "off" for 1 and 0.
label() {
  case "$1:$2" in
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
# own value), the usual values better than it, and the current value.
choices() {
  local id="$1" default values=() v r default_rank current
  case "$id" in
    device)
      printf '%s\n' "${DEVICE_KEYS[@]}"
      check device "${VAL[device]}" || echo "${VAL[device]}"
      echo skip
      return
      ;;
    pacing | gamemode)
      printf '%s\n' 1 0
      return
      ;;
    rate) default=$DEFAULT_RATE values=(192000 96000 48000) ;;
    period) default=$(($(rate) * DEFAULT_PERIOD_MS / 1000)) values=(16 32 64 128 256 512 1024) ;;
    buffer)
      default=$(($(rate) * DEFAULT_BUFFER_MS / 1000))
      values=($((VAL[period] * 2)) $((VAL[period] * 3)) $((VAL[period] * 4)))
      ;;
    update) default=$DEFAULT_UPDATE_RATE values=(2000 1500) ;;
    slots) default=$DEFAULT_PACING_SLOTS values=(1 2 3 4) ;;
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
  local key="${VAL[device]}"
  if [ "$key" != skip ] && [ -z "${DEVICE_NAME[$key]+x}" ]; then
    echo "no playback device $key (see aplay -l); pick another one"
  fi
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
    info "remembered your ${WHAT[$id]}: ${v/ /,}"
  done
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

# Lines "<label>  <description>", labels padded to one width: label KEY... -> LINES.
lines_for() {
  local id="$1" k width=0
  shift
  for k in "$@"; do
    k="$(label "$id" "$k")"
    [ "${#k}" -le "$width" ] || width="${#k}"
  done
  LINES_OUT=()
  for k in "$@"; do
    LINES_OUT+=("$(printf '%-*s  %s' "$width" "$(label "$id" "$k")" "$(describe "$id" "$k")")")
  done
}

# Lets the user pick a value for ID; Esc keeps the old one.
edit() {
  local id="$1" keys=() args=() i current="" typed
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
  if [ "$PICKED" = "<typed>" ]; then
    typed="$(gum input --header="${TITLE[$id]} (${RANGE[$id]})" --value="${VAL[$id]/#unset/}")" || return 0
    if ! check "$id" "$typed"; then
      STATUS="\"$typed\" is not a ${WHAT[$id]} in ${RANGE[$id]}"
      return
    fi
    PICKED="$typed"
  fi
  VAL[$id]="$PICKED" ORIGIN[$id]=remembered
  [ "$id" != period ] || default_buffer
}

# Shows all settings until the user picks Launch; fails on Esc.
# The cursor starts on Launch, so Enter starts osu with the remembered picks.
main_menu() {
  local id args=() width=0 line selected="▶ Launch osu" header problem
  while :; do
    args=() width=0
    for id in "${IDS[@]}"; do
      line="$(label "$id" "${VAL[$id]}")"
      [ "${#line}" -le "$width" ] || width="${#line}"
    done
    for id in "${IDS[@]}"; do
      visible "$id" || continue
      line="$(printf '%-19s %-*s  %s' "${TITLE[$id]}" "$width" "$(label "$id" "${VAL[$id]}")" \
        "$(describe "$id" "${VAL[$id]}")")"
      if lock "$id" >/dev/null; then line+="  (fixed: $(lock "$id"))"; fi
      args+=("$line" "$id")
      [ "$id" != "${PICKED:-}" ] || selected="$line"
    done
    args+=("▶ Launch osu" launch)
    header="osu-perf-launcher: Enter changes a setting or launches, Esc quits."
    [ -z "$STATUS" ] || header+=$'\n'"$STATUS"
    STATUS=""
    choose "$header"$'\n' "$selected" "${args[@]}" || return 1
    if [ "$PICKED" = launch ]; then
      problem="$(problems)"
      [ -n "$problem" ] || return 0
      STATUS="$problem"
      selected="▶ Launch osu"
    else
      id="$PICKED"
      edit "$id"
      PICKED="$id"
    fi
  done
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

[ "$#" -ge 1 ] || die "no osu command given"
command -v "$1" >/dev/null || die "$1: command not found"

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

for id in rate period buffer update pacing slots; do
  lock "$id" >/dev/null && continue
  if visible "$id" && is_number "${VAL[$id]}"; then
    export "${ENV_VAR[$id]}=${VAL[$id]}"
  else
    unset "${ENV_VAR[$id]}"
  fi
done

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

run=("$ALSAFORCE" -- "$@")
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
