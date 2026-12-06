# Arguments: OSU [OSU ARGS...]. The package puts the wrapped osu command first.
#
# Picks an ALSA playback device, a sample rate, a period size and a buffer
# size, points osu at the device, takes its card from PipeWire, and runs the
# OSU command with alsaforce ($ALSAFORCE, set by the package), which forces
# them on the device. The card goes back to PipeWire when the game exits.
#
# These variables skip their menu:
#   OSU_PERF_LAUNCHER_CARD=ID[,DEV]  (e.g. DX1 or DX1,0; skip to not set one)
#   ALSAFORCE_RATE=HZ                (e.g. 192000)
#   ALSAFORCE_PERIOD=FRAMES          (e.g. 64)
#   ALSAFORCE_BUFFER=FRAMES          (e.g. 128)
#   OSU_FRAMEWORK_MAXIMUM_FPS=HZ     (e.g. 2000)
#   OSU_FRAMEWORK_FRAME_PACING=1|0
#   OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS=1..8
# Without a terminal, the remembered picks are used. The audio device must
# then be remembered (or set) and plugged in.

# The directory and the card variable keep the launcher's old name, so earlier picks stay.
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher"
# Remembered picks, written by the menus.
SAVED="$STATE/soundcard" # "<card id> <device>"
SAVED_RATE="$STATE/rate"
SAVED_PERIOD="$STATE/period"
SAVED_BUFFER="$STATE/buffer"
SAVED_UPDATE_RATE="$STATE/update-rate"
SAVED_FRAME_PACING="$STATE/frame-pacing"
SAVED_PACING_SLOTS="$STATE/pacing-slots"
# osu's own sample rate, period and buffer (in ms), which stay when the
# variables are not set.
DEFAULT_RATE=44100
DEFAULT_PERIOD_MS=10
DEFAULT_BUFFER_MS=20
# osu-framework keeps its settings, the audio device among them, here.
FRAMEWORK_INI="${XDG_DATA_HOME:-$HOME/.local/share}/osu/framework.ini"

info() { printf 'osu-perf-launcher: %s\n' "$*" >&2; }
die() {
  info "$*"
  exit 1
}

# --- menus ------------------------------------------------------------------

have_terminal() { [ -t 0 ] && [ -t 2 ]; }

# menu PROMPT CURRENT KEY DESC [KEY DESC]... -> PICKED (a KEY).
# Menu lines are "<key>  <desc>", keys padded to one width. The cursor starts
# on CURRENT.
# With MENU_CUSTOM=1, Enter on typed text that matches no line picks the text.
# MENU_HEADER, if set, is a line shown above the menu lines.
menu() {
  local prompt="$1" current="$2" keys=() lines=() width=0 i at=0 choice footer bind=()
  shift 2
  while [ "$#" -ge 2 ]; do
    keys+=("$1")
    lines+=("$2")
    shift 2
  done
  for i in "${!keys[@]}"; do
    [ "${#keys[i]}" -le "$width" ] || width="${#keys[i]}"
  done
  for i in "${!keys[@]}"; do
    lines[i]="$(printf '%-*s  %s' "$width" "${keys[i]}" "${lines[i]}")"
  done
  for i in "${!keys[@]}"; do
    if [ "${keys[i]}" = "$current" ]; then
      at="$i"
      break
    fi
  done

  footer='↑/↓ move   Enter pick   Esc cancel   type to filter'
  if [ "${MENU_CUSTOM:-}" = 1 ]; then
    footer="$footer (or a value of your own)"
    bind=(--bind 'enter:accept-or-print-query')
  fi
  choice="$(printf '%s\n' "${lines[@]}" | fzf --prompt="$prompt> " --height=~100% --reverse \
    --footer="$footer" --header="${MENU_HEADER:-}" --bind "load:pos($((at + 1)))" "${bind[@]}")" || die "nothing picked"
  PICKED="${choice%%  *}"
  PICKED="${PICKED%% *}"
}

# remember FILE OLD NEW WHAT: writes NEW to FILE if it is not OLD.
remember() {
  [ "$3" != "$2" ] || return 0
  mkdir -p "$STATE"
  printf '%s\n' "$3" >"$1"
  info "remembered your $4: ${3/ /,}"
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

# Sets KEY ("<card id>,<device>", or "skip" to not set osu's audio device).
pick_device() {
  local saved="" saved_dev="" args=() key idx name
  if [ -r "$SAVED" ]; then read -r saved saved_dev <"$SAVED" || true; fi
  saved="$saved${saved_dev:+,$saved_dev}"

  # Without a menu, never fall back to another card: it can be the one the
  # desktop plays on. resolve_device stops if the card is unplugged.
  if ! have_terminal; then
    [ -n "$saved" ] ||
      die "no remembered audio device: start osu once from a terminal, or set OSU_PERF_LAUNCHER_CARD"
    KEY="$saved"
    return 0
  fi

  while IFS=$'\t' read -r key idx name; do
    args+=("$key" "$name")
  done < <(list_devices)
  args+=(skip "skip this step")

  MENU_HEADER="A picked card is set as osu's output device before it starts, and PipeWire lets go of the card while osu runs." \
    menu 'audio device' "$saved" "${args[@]}"
  KEY="$PICKED"
  remember "$SAVED" "${saved/,/ }" "${KEY/,/ }" "audio device"
}

# --- sample rate and period size --------------------------------------------

# pick_number VAR FILE WHAT DEFAULT CHECK RANGE DESCRIBE RANK VALUE...
# Exports VAR: the pick from a menu, or without a terminal the remembered pick.
# The menu lists "unset" (VAR stays unset, so osu uses its own value DEFAULT),
# the VALUEs better than DEFAULT, and the remembered pick, best first. Others in
# RANGE can be typed. A VAR that is set already only gets checked.
# CHECK VALUE tells if VALUE is in RANGE (a text for messages).
# DESCRIBE VALUE prints a line about VALUE, or about DEFAULT for "unset".
# RANK VALUE prints a number which is higher for better values.
# The cursor starts on the remembered pick, or else on PICK_CURSOR if set, or
# else on "unset".
pick_number() {
  local var="$1" file="$2" what="$3" default="$4" check="$5" range="$6" describe="$7" rank="$8"
  local saved="" v r default_rank args=()
  shift 8
  if [ -n "${!var:-}" ]; then
    "$check" "${!var}" || die "$var=${!var} is not a $what in $range"
    return 0
  fi
  if [ -r "$file" ]; then read -r saved <"$file" || true; fi
  [ "$saved" != default ] || saved="unset" # its name in earlier versions
  # The file goes into shell arithmetic later: never trust its text.
  if [ -n "$saved" ] && [ "$saved" != unset ] && ! "$check" "$saved"; then
    info "ignoring the remembered $what \"$saved\": not in $range"
    saved=""
  fi

  if have_terminal; then
    default_rank="$("$rank" "$default")"
    while read -r r v; do
      if [ "$v" = "$default" ]; then
        args+=(unset "$("$describe" unset)")
      else
        args+=("$v" "$("$describe" "$v")")
      fi
    done < <(
      # A value of your own from an earlier run goes on the list too.
      for v in "$@" "$default" "${saved/#unset/}"; do
        [ -n "$v" ] || continue
        r="$("$rank" "$v")"
        [ "$v" = "$default" ] || [ "$v" = "$saved" ] || [ "$r" -gt "$default_rank" ] || continue
        printf '%s %s\n' "$r" "$v"
      done | sort -k1,1nr -k2,2 -u
    )
    v="${saved:-${PICK_CURSOR:-unset}}"
    [ "$v" != "$default" ] || v="unset"
    MENU_CUSTOM=1 menu "$what" "$v" "${args[@]}"
    [ "$PICKED" = unset ] || "$check" "$PICKED" || die "\"$PICKED\" is not a $what in $range"
    remember "$file" "$saved" "$PICKED" "$what"
  elif [ -n "$saved" ]; then
    PICKED="$saved"
  else
    return 0
  fi
  [ "$PICKED" = unset ] || export "$var=$PICKED"
}

# Values outside these ranges fail in the driver or crackle loudly.
RATE_RANGE="8000..384000 Hz"
PERIOD_RANGE="8..8192 frames"
BUFFER_RANGE="16..65536 frames"

# The regex comes first: shell arithmetic runs code hidden in other text.
# shellcheck disable=SC2329 # called by pick_number
check_rate() { [[ $1 =~ ^[1-9][0-9]{3,5}$ ]] && [ "$1" -ge 8000 ] && [ "$1" -le 384000 ]; }

# shellcheck disable=SC2329 # called by pick_number
check_period() { [[ $1 =~ ^[1-9][0-9]{0,3}$ ]] && [ "$1" -ge 8 ] && [ "$1" -le 8192 ]; }

# shellcheck disable=SC2329 # called by pick_number
check_buffer() { [[ $1 =~ ^[1-9][0-9]{1,4}$ ]] && [ "$1" -ge 16 ] && [ "$1" -le 65536 ]; }

# shellcheck disable=SC2329 # called by pick_number
rank_number() { echo "$1"; }

# shellcheck disable=SC2329 # called by pick_number
describe_rate() {
  if [ "$1" = unset ]; then
    echo "osu's $DEFAULT_RATE Hz"
  else
    echo "Hz"
  fi
}

# ms FRAMES RATE: prints the length in ms, e.g. "1.33 ms".
# shellcheck disable=SC2329 # called by describe_frames
ms() {
  local cms=$((($1 * 100000 + $2 / 2) / $2)) # hundredths of a ms, rounded
  printf '%d.%02d ms' "$((cms / 100))" "$((cms % 100))"
}

rate() { echo "${ALSAFORCE_RATE:-$DEFAULT_RATE}"; }

# describe_frames FRAMES: e.g. "64 frames = 0.33 ms at 192000 Hz".
# shellcheck disable=SC2329 # called by describe_period and describe_buffer
describe_frames() { echo "$1 frames = $(ms "$1" "$(rate)") at $(rate) Hz"; }

# Shorter is better: minus the length in µs at the picked sample rate.
# shellcheck disable=SC2329 # called by pick_number
rank_frames() { echo "$((-$1 * 1000000 / $(rate)))"; }

# shellcheck disable=SC2329 # called by pick_number
describe_period() {
  if [ "$1" = unset ]; then
    echo "osu's $DEFAULT_PERIOD_MS ms"
  else
    describe_frames "$1"
  fi
}

# shellcheck disable=SC2329 # called by pick_number
describe_buffer() {
  if [ "$1" = unset ]; then
    echo "osu's $DEFAULT_BUFFER_MS ms, whatever the period"
  else
    echo "$(describe_frames "$1"), $(periods "$1")"
  fi
}

# periods BUFFER: how many periods the buffer holds, e.g. "2 periods".
# shellcheck disable=SC2329 # called by describe_buffer
periods() {
  if [ $(($1 % ALSAFORCE_PERIOD)) = 0 ]; then
    echo "$(($1 / ALSAFORCE_PERIOD)) periods"
  else
    echo "not a whole number of periods"
  fi
}

pick_rate() {
  MENU_HEADER="A higher rate makes a period of the same number of frames shorter, but the gain is small at best and depends on the card;"$'\n'"a rate the card does not support falls back to another one, which can be worse (see \"rate\" in /proc/asound/card*/pcm*/sub*/hw_params while osu runs)."$'\n'"If unsure, leave it unset." \
    pick_number ALSAFORCE_RATE "$SAVED_RATE" "sample rate" "$DEFAULT_RATE" \
    check_rate "$RATE_RANGE" describe_rate rank_number 192000 96000 48000
}

# Only the periods shorter than osu's 10 ms at the picked sample rate show.
pick_period() {
  MENU_HEADER="The game writes audio once per period. Shorter periods give it less time to write the next one."$'\n'"The latency comes from the buffer, picked next." \
    pick_number ALSAFORCE_PERIOD "$SAVED_PERIOD" "period size" "$(($(rate) * DEFAULT_PERIOD_MS / 1000))" \
    check_period "$PERIOD_RANGE" describe_period rank_frames 16 32 64 128 256 512 1024
}

# Lists buffers of 2, 3 and 4 periods that are shorter than osu's 20 ms.
pick_buffer() {
  PICK_CURSOR=$((ALSAFORCE_PERIOD * 2)) \
    MENU_HEADER="Smaller buffers play hit sounds sooner, but too small ones crackle or pop, sometimes only under CPU load"$'\n'"and as rarely as once a minute or two: play a few full maps before you keep one. Most cards need at least 2 periods." \
    pick_number ALSAFORCE_BUFFER "$SAVED_BUFFER" "buffer size" "$(($(rate) * DEFAULT_BUFFER_MS / 1000))" \
    check_buffer "$BUFFER_RANGE" describe_buffer rank_frames \
    $((ALSAFORCE_PERIOD * 2)) $((ALSAFORCE_PERIOD * 3)) $((ALSAFORCE_PERIOD * 4))
}

# --- update rate ------------------------------------------------------------

# The most update frames per second; with an unlimited frame limiter, also draw
# frames. The llm-perf-patches branch of osu-framework reads it, the release does
# not. Unset, it is 1000, as in the release.
UPDATE_RATE_RANGE="60..10000 Hz"

# shellcheck disable=SC2329 # called by pick_number
check_update_rate() { [[ $1 =~ ^[1-9][0-9]{1,4}$ ]] && [ "$1" -ge 60 ] && [ "$1" -le 10000 ]; }

# shellcheck disable=SC2329 # called by pick_number
# Input arrives at a random time, so it waits half a frame on average for the next one.
describe_update_rate() {
  if [ "$1" = unset ]; then
    echo "osu's 1000 $(describe_update_rate 1000)"
  else
    echo "Hz: input waits $(ms 1 $(($1 * 2))) on average for the next frame ($(ms 1 "$1") at most)"
  fi
}

pick_update_rate() {
  MENU_HEADER="Higher rates make input wait less for the next frame, at the cost of more CPU and GPU time;"$'\n'"with a frame limiter of Unlimited, or a limit at or above this rate, each frame is also drawn right away." \
    pick_number OSU_FRAMEWORK_MAXIMUM_FPS "$SAVED_UPDATE_RATE" "update rate" 1000 \
    check_update_rate "$UPDATE_RATE_RANGE" describe_update_rate rank_number 2000 1500
}

# --- frame pacing -----------------------------------------------------------

# Exports OSU_FRAMEWORK_FRAME_PACING: the pick from a menu, or without a
# terminal the remembered pick. Unset, the llm-perf-patches branch of
# osu-framework turns it on; the release does not read it.
pick_frame_pacing() {
  local saved=""
  if [ -n "${OSU_FRAMEWORK_FRAME_PACING:-}" ]; then
    [[ $OSU_FRAMEWORK_FRAME_PACING =~ ^[01]$ ]] ||
      die "OSU_FRAMEWORK_FRAME_PACING=$OSU_FRAMEWORK_FRAME_PACING is not 1 or 0"
    return 0
  fi
  if [ -r "$SAVED_FRAME_PACING" ]; then read -r saved <"$SAVED_FRAME_PACING" || true; fi
  [[ $saved =~ ^[01]$ ]] || saved=""

  if have_terminal; then
    MENU_HEADER="On, osu draws one frame per refresh and finishes it just before the compositor shows it."$'\n'"Only on Wayland with OpenGL and without VSync; other setups draw as if it were off." \
      menu 'frame pacing' "${saved:-1}" \
      1 "on: the shown frame is the newest it can be" \
      0 "off: frames as fast as the frame limiter allows"
    remember "$SAVED_FRAME_PACING" "$saved" "$PICKED" "frame pacing"
    saved="$PICKED"
  fi
  [ -z "$saved" ] || export OSU_FRAMEWORK_FRAME_PACING="$saved"
}

# --- frames per refresh -----------------------------------------------------

# The most frames the frame pacing draws per refresh. Unset, as many as fit and
# the frame limiter allows, up to 8. The llm-perf-patches branch of
# osu-framework reads it, the release does not.
PACING_SLOTS_RANGE="1..8"

# shellcheck disable=SC2329 # called by pick_number
check_pacing_slots() { [[ $1 =~ ^[1-8]$ ]]; }

# Fewer is listed first: with VRR, a late frame without a backup only delays the refresh.
# shellcheck disable=SC2329 # called by pick_number
rank_pacing_slots() { echo "$((-$1))"; }

# shellcheck disable=SC2329 # called by pick_number
describe_pacing_slots() {
  case "$1" in
    unset) echo "unlimited, up to framerate limit. Recommended for non-VRR" ;;
    1) echo "no backups: Recommended for VRR" ;;
    *) echo "maximum of $1 times the refresh rate (so a late frame costs 1/$1 of a refresh)" ;;
  esac
}

pick_pacing_slots() {
  MENU_HEADER="Max number of slots for frame pacer. With a compositor with VRR-backstopped JIT late rendering supporrt always pick 1, since it just wastes resources otherwise."$'\n'"In other cases, Unset is recommended as higher slots number makes osu frame pacer overshoot smoother." \
    pick_number OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS "$SAVED_PACING_SLOTS" "frames per refresh" 8 \
    check_pacing_slots "$PACING_SLOTS_RANGE" describe_pacing_slots rank_pacing_slots 1 2 3 4
}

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

if [ -n "${OSU_PERF_LAUNCHER_CARD:-}" ]; then
  KEY="$OSU_PERF_LAUNCHER_CARD"
  [ "$KEY" = skip ] || [[ $KEY == *,* ]] || KEY="$KEY,0"
else
  pick_device
fi
if [ "$KEY" != skip ]; then
  resolve_device
  set_osu_device
fi
pick_rate
pick_period
# With osu's 10 ms period, osu's own buffer is the smallest that fits.
[ -z "${ALSAFORCE_PERIOD:-}" ] || pick_buffer
pick_update_rate
pick_frame_pacing
[ "${OSU_FRAMEWORK_FRAME_PACING:-}" = 0 ] || pick_pacing_slots

period="${ALSAFORCE_PERIOD:+$ALSAFORCE_PERIOD frames}"
buffer="${ALSAFORCE_BUFFER:+$ALSAFORCE_BUFFER frames}"
settings="$(rate) Hz, period ${period:-of osu}, buffer ${buffer:-of osu}"
if [ "$KEY" != skip ]; then
  take_card
  info "playing on $KEY ($BASS_NAME) at $settings; nothing else can use it until the game closes"
else
  info "playing on the audio device selected in osu at $settings"
fi
[ -z "${OSU_FRAMEWORK_MAXIMUM_FPS:-}" ] || info "updating at up to $OSU_FRAMEWORK_MAXIMUM_FPS Hz"
[ "${OSU_FRAMEWORK_FRAME_PACING:-}" != 0 ] || info "frame pacing off"
[ -z "${OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS:-}" ] || info "at most $OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS frames per refresh"

# Bash runs a trap only after a foreground command ends. `wait` returns at
# once on a trapped signal, so the signal goes on to the game and the loop
# waits until the game is gone before the EXIT trap gives the card back.
# A non-interactive bash starts background commands with SIGINT and SIGQUIT
# ignored, and the game would inherit that, so restore their default first.
env --default-signal=INT,QUIT "$ALSAFORCE" -- "$@" &
child=$!
trap 'kill -INT "$child" 2>/dev/null || true' INT
trap 'kill -TERM "$child" 2>/dev/null || true' TERM HUP
while kill -0 "$child" 2>/dev/null; do
  wait "$child" || true
done
status=0
wait "$child" || status=$?
exit "$status"
