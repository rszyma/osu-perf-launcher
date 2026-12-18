# Usage: osu-perf-doctor [--pid PID]
#
# Checks the system for settings which affect latency in osu, and a running osu
# (the first process named "osu!", or PID) for what it got. It only reads.

pid=""
case "${1:-}" in
  "") ;;
  --pid)
    [[ ${2:-} =~ ^[0-9]+$ ]] || {
      echo "usage: osu-perf-doctor [--pid PID]" >&2
      exit 2
    }
    pid="$2"
    ;;
  *)
    echo "usage: osu-perf-doctor [--pid PID]" >&2
    exit 2
    ;;
esac

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  bold=$'\e[1m' dim=$'\e[2m' green=$'\e[32m' cyan=$'\e[36m' yellow=$'\e[33m' reset=$'\e[0m'
else
  bold="" dim="" green="" cyan="" yellow="" reset=""
fi

section() { printf '\n%s%s%s\n' "$bold" "$1" "$reset"; }

# report ok|info|warn NAME DETAIL [HINT]: DETAIL and HINT can have more lines.
report() {
  local tag line first=1
  case "$1" in
    ok) tag="${green}ok  ${reset}" ;;
    info) tag="${cyan}info${reset}" ;;
    warn) tag="${yellow}warn${reset}" ;;
  esac
  while IFS= read -r line; do
    if [ "$first" = 1 ]; then
      printf '  %s  %s%s%s: %s\n' "$tag" "$bold" "$2" "$reset" "$line"
      first=0
    else
      printf '        %s\n' "$line"
    fi
  done <<<"$3"
  first=1
  [ -n "${4:-}" ] && while IFS= read -r line; do
    if [ "$first" = 1 ]; then line="→ $line"; else line="  $line"; fi
    printf '        %s%s%s\n' "$dim" "$line" "$reset"
    first=0
  done <<<"$4"
  return 0
}

read_file() { cat "$1" 2>/dev/null || true; }

# The kernel's build options, if it has /proc/config.gz.
config="$(zcat /proc/config.gz 2>/dev/null || true)"
config_value() { sed -n "s/^$1=//p" <<<"$config"; }

# --- system -----------------------------------------------------------------

section System

release="$(read_file /proc/sys/kernel/osrelease)"
IFS=. read -r major minor _ <<<"$release"
if [ "${major:-0}" -gt 6 ] || { [ "${major:-0}" = 6 ] && [ "${minor%%[!0-9]*}" -ge 12 ]; }; then
  report ok Kernel "$release: threads can ask for a shorter scheduler slice (the patched osu-framework does)"
else
  report warn Kernel "$release: before 6.12 the scheduler ignores the shorter slice which osu's game threads ask for,
so a busy CPU can keep a woken osu thread waiting for a default slice of about 3 ms" "use Linux 6.12 or later"
fi

# The preemption model: how soon a woken thread can take the CPU from a task in the kernel.
# Only root can read the current mode; it is in parentheses, e.g. "none voluntary (full) lazy".
mode="$(sed -n 's/.*(\([a-z]*\)).*/\1/p' /sys/kernel/debug/sched/preempt 2>/dev/null || true)"
[ -n "$mode" ] || mode="$(tr ' ' '\n' </proc/cmdline | sed -n 's/^preempt=//p')"
if [ -z "$mode" ] && [ -n "$config" ]; then
  if [ "$(config_value CONFIG_PREEMPT_RT)" = y ]; then
    mode=rt
  elif [ "$(config_value CONFIG_PREEMPT_LAZY)" = y ] && [ "$(config_value CONFIG_PREEMPT)" != y ]; then
    mode=lazy
  elif [ "$(config_value CONFIG_PREEMPT)" = y ]; then
    mode=full
  elif [ "$(config_value CONFIG_PREEMPT_VOLUNTARY)" = y ]; then
    mode=voluntary
  elif [ "$(config_value CONFIG_PREEMPT_NONE)" = y ]; then
    mode=none
  fi
fi
hz="$(config_value CONFIG_HZ)"
tick="a tick${hz:+ ($((1000 / hz)) ms at CONFIG_HZ=$hz)}"
if [ "$(config_value CONFIG_PREEMPT_DYNAMIC)" = y ]; then
  fix="boot with preempt=full"
else
  fix="use a kernel built with CONFIG_PREEMPT=y, or with CONFIG_PREEMPT_DYNAMIC=y and boot with preempt=full"
fi
case "$mode" in
  full | rt) report ok Preemption "$mode: a woken thread preempts kernel code at once" ;;
  lazy) report info Preemption "lazy: on a busy CPU, a woken osu thread can wait up to $tick for the running task" "$fix" ;;
  voluntary) report info Preemption "voluntary: a woken osu thread waits while another task runs kernel code, until that code yields" "$fix" ;;
  "") report info Preemption "unknown: the kernel has no /proc/config.gz" ;;
  *) report warn Preemption "$mode: a woken osu thread waits until another task leaves the kernel" "$fix" ;;
esac

clocksource="$(read_file /sys/devices/system/clocksource/clocksource0/current_clocksource)"
case "$clocksource" in
  tsc | kvm-clock | arch_sys_counter | hyperv_clocksource_tsc_page)
    report ok "Clock source" "$clocksource: reading the time needs no system call"
    ;;
  "") report info "Clock source" "unknown" ;;
  *)
    report warn "Clock source" "$clocksource: each clock read is a system call of about a microsecond, and osu reads it many times per frame" \
      "look for \"clocksource\" in \`journalctl -k\`: the kernel switches away from tsc when it finds it unstable"
    ;;
esac

if [ -n "$config" ]; then
  if [ "$(config_value CONFIG_HIGH_RES_TIMERS)" = y ] && ! grep -qw 'highres=off' /proc/cmdline; then
    report ok Timers "high resolution: sleeps end on time instead of on the next tick"
  else
    report warn Timers "low resolution: sleeps end on the next tick" \
      "use a kernel with CONFIG_HIGH_RES_TIMERS=y, and do not boot with highres=off"
  fi
fi

# Timer slack lets the kernel end a sleep later, to wake the CPU less often. osu
# inherits it, and its frame pacing and frame limiter sleep until a deadline.
slack="$(read_file /proc/self/timerslack_ns)"
slack="${slack:-50000}"
if [ "$slack" -le 1000 ]; then
  report ok "Timer slack" "$slack ns: sleeps end on time"
else
  report info "Timer slack" "$((slack / 1000)) µs (inherited by osu): its frame pacing and frame limiter can wake up to $((slack / 1000)) µs after their deadline" \
    "threads with a real-time policy get no slack"
fi

if [ -d /sys/devices/system/cpu/cpufreq ]; then
  # Not every driver has every file.
  uniq_of() { { cat /sys/devices/system/cpu/cpufreq/policy*/"$1" 2>/dev/null || true; } | sort -u | paste -sd/; }
  drivers="$(uniq_of scaling_driver)" governors="$(uniq_of scaling_governor)" epps="$(uniq_of energy_performance_preference)"
  detail="$drivers with the $governors governor${epps:+, energy preference $epps}"
  hint="gamemode's default config switches to the performance governor while a game runs"
  # intel_pstate and amd-pstate-epp pick the clock themselves under "powersave",
  # by the energy preference; other drivers run at the lowest clock.
  if [[ /$governors/ == */powersave/* ]] && [[ $drivers != intel_pstate && $drivers != amd-pstate-epp ]]; then
    report warn "CPU clocks" "$detail: the CPU stays at its lowest clock" "$hint"
  elif [[ /$epps/ == */power/* || /$epps/ == */balance_power/* ]]; then
    report warn "CPU clocks" "$detail: the CPU clocks up slowly, so short bursts of work take longer" "$hint"
  elif [ "$governors" = performance ]; then
    report ok "CPU clocks" "$detail"
  elif [ -n "$governors" ]; then
    report info "CPU clocks" "$detail: the CPU clocks down while idle and up under load" "$hint"
  fi
fi

# amdgpu's power level. With frame pacing the GPU idles between frames and
# clocks down, so each frame takes longer on it.
for file in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
  [ -r "$file" ] || continue
  card="${file#/sys/class/drm/}" card="${card%%/*}"
  level="$(read_file "$file")"
  if [ "$level" = auto ]; then
    report info "GPU clocks" "$card: auto. With frame pacing the GPU idles between frames and can clock down,
so each frame takes longer on it" "while osu runs: echo high | sudo tee $file
(for example from gamemode's start and end scripts)"
  else
    report ok "GPU clocks" "$card: $level"
  fi
done

if command -v gamemoderun >/dev/null; then
  # Later files override earlier ones.
  ini_value() {
    { cat /etc/gamemode.ini "${XDG_CONFIG_HOME:-$HOME/.config}/gamemode.ini" 2>/dev/null || true; } |
      sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" | tail -n 1
  }
  renice="$(ini_value renice)" governor="$(ini_value desiredgov)"
  detail="renice=${renice:-0}, desiredgov=${governor:-performance}"
  if [[ ${renice:-0} =~ ^[1-9][0-9]*$ ]]; then
    report ok Gamemode "$detail"
  else
    report info Gamemode "$detail: osu keeps the nice value of the other programs" \
      "renice = 10 in the [general] section gives osu nice -10, so other programs take less CPU from it"
  fi
else
  report info Gamemode "gamemoderun not found" "on NixOS: programs.gamemode.enable = true"
fi

# osu-framework asks for no real-time priority and no nice value, so the limits
# matter only to tools which change them for osu.
rtprio="$(ulimit -r)" nicelimit="$(ulimit -e)"
[ "$rtprio" != unlimited ] || rtprio=99
[ "$nicelimit" != unlimited ] || nicelimit=40
if [ "$rtprio" = 0 ]; then rtprio="no real-time priority"; else rtprio="real-time priority up to $rtprio"; fi
# RLIMIT_NICE n allows a nice value down to 20 - n.
if [ "$nicelimit" -le 20 ]; then nicelimit="no negative nice"; else nicelimit="nice down to $((20 - nicelimit))"; fi
rtkit="does not run"
for comm in /proc/[0-9]*/comm; do
  if [ "$(read_file "$comm")" = rtkit-daemon ]; then
    rtkit=runs
    break
  fi
done
report info "Priority limits" "osu's own threads may use $rtprio and $nicelimit; rtkit $rtkit.
osu-framework asks for neither, so these matter only to tools which do it for osu"

if [ -n "${WAYLAND_DISPLAY:-}" ] && [[ ${SDL_VIDEODRIVER:-} != *x11* ]]; then
  report ok Session "Wayland: frame pacing can work"
elif [ -n "${WAYLAND_DISPLAY:-}" ]; then
  report warn Session "Wayland, but SDL_VIDEODRIVER asks for X11: frame pacing works only on Wayland" "unset SDL_VIDEODRIVER for osu"
else
  report info Session "not Wayland: frame pacing works only on Wayland"
fi

if pw-dump >/dev/null 2>&1; then
  report ok PipeWire "runs: the launcher can take a card from it while osu plays"
else
  report info PipeWire "not running: the launcher only checks that the card is free"
fi

# Full and low speed devices behind a high speed (USB 2.0) hub go through its transaction
# translator: the host starts each transfer in one 125 µs microframe and collects the data
# 2-3 microframes later. High speed devices (most 4-8 kHz mice) are only repeated by the hub.
behind_hub="" direct=0
for dev in /sys/bus/usb/devices/[0-9]*-*; do
  port="${dev##*/}"
  [[ $port != *:* ]] || continue
  speed="$(read_file "$dev/speed")"
  [ "$speed" = 12 ] || [ "$speed" = 1.5 ] || continue
  # Only devices with an input device: keyboards, mice, keypads (not RGB or Bluetooth chips).
  has_input=0
  for input in "$dev/$port":*/*/input/input*; do
    [ ! -e "$input" ] || { has_input=1; break; }
  done
  [ "$has_input" = 1 ] || continue
  label="$(read_file "$dev/product")"
  label="${label#"${label%%[![:space:]]*}"}"
  [ -n "$label" ] || label="$(read_file "$dev/idVendor"):$(read_file "$dev/idProduct")"
  if [[ $port == *.* ]] && [ "$(read_file "/sys/bus/usb/devices/${port%.*}/speed")" = 480 ]; then
    behind_hub+="$label (port $port)"$'\n'
  else
    direct=$((direct + 1))
  fi
done
if [ -n "$behind_hub" ]; then
  report info "USB input" "behind a USB 2.0 hub, each key press or click can arrive about 0.1-0.4 ms later:
${behind_hub%$'\n'}" "plug the one you play with into a port without a hub (lsusb -t: right under a root_hub)"
elif [ "$direct" -gt 0 ]; then
  report ok "USB input" "$direct keyboards, mice or keypads at 12 Mbit/s or less, none behind a USB 2.0 hub"
fi

# --- a running osu ----------------------------------------------------------

if [ -z "$pid" ]; then
  for comm in /proc/[0-9]*/comm; do
    if [ "$(read_file "$comm")" = 'osu!' ]; then
      pid="${comm#/proc/}" pid="${pid%/comm}"
      break
    fi
  done
fi
if [ -z "$pid" ] || [ ! -d "/proc/$pid" ]; then
  section osu
  report info "Not running" "start osu and run this again to check what it got"
  exit 0
fi
section "osu (pid $pid)"

environ="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null || true)"
env_of() { sed -n "s/^$1=//p" <<<"$environ"; }
if [ -z "$environ" ]; then
  report info Variables "cannot read them (another user's process?)"
else
  none="none of the launcher's"
  set_vars="$({ grep -E '^(OSU_FRAMEWORK_(MAXIMUM_FPS|FRAME_PACING|FRAME_PACING_MAX_SLOTS|GPU_FENCE)|ALSAFORCE_(RATE|PERIOD|BUFFER)|SDL_VIDEODRIVER)=' <<<"$environ" || true; } | paste -sd' ')"
  if [ -n "$(env_of WAYLAND_DISPLAY)" ] && [[ $(env_of SDL_VIDEODRIVER) != *x11* ]]; then
    report ok Variables "${set_vars:-$none}"
  else
    report warn Variables "${set_vars:-$none}
not on Wayland: frame pacing is off"
  fi
fi

# The game threads. osu-framework runs the Input thread on the main thread, which keeps the
# process name. The others start with their names, cut to 15 bytes: "Update (GameThread)".
# BASS's threads take the name of the Audio thread, which creates them after it starts.
# The patched osu-framework asks for a 0.5 ms slice for the game threads and BASS's threads.
lines="" default_slice="" missing="" others="" baseline_nice=""
declare -A bass_count=()
bass_order=() other_names=() other_policies=() other_nices=() other_scheds=()

# Sets thread_desc to "SCHED, slice N ms" for TASK, and notes NAME in default_slice
# when a normal policy thread kept the default slice.
describe_thread() { # NAME SCHED POLICY TASK
  local slice
  slice="$(sed -n 's/^se\.slice[[:space:]]*:[[:space:]]*//p' "$4/sched" 2>/dev/null || true)"
  if [ -n "$slice" ]; then
    thread_desc="$2, slice $(awk -v s="$slice" 'BEGIN { printf "%.2f ms", s / 1e6 }')"
    [ "$3" != 0 ] || [ "$slice" -le 500000 ] || [[ " $default_slice" == *" $1 "* ]] || default_slice+="$1 "
  else
    thread_desc="$2, slice unknown"
  fi
}

audio_seen=0
for tid in $(printf '%s\n' "/proc/$pid"/task/* | sed 's|.*/||' | sort -n); do
  task="/proc/$pid/task/$tid"
  name="$(read_file "$task/comm")"
  stat="$(read_file "$task/stat")"
  # The fields after "(comm)", which can hold spaces: state is field 3.
  read -ra fields <<<"${stat##*) }"
  nice="${fields[16]:-0}" rtprio="${fields[37]:-0}" policy="${fields[38]:-0}"
  case "$policy" in
    0) sched="nice $nice" ;;
    1) sched="FIFO $rtprio" ;;
    2) sched="RR $rtprio" ;;
    3) sched="batch, nice $nice" ;;
    5) sched="idle, nice $nice" ;;
    6) sched="deadline" ;;
    *) sched="policy $policy" ;;
  esac
  short=""
  if [ "$tid" = "$pid" ]; then
    short=Input
  else
    case "$name" in
      "Update ("* | "Draw ("*) short="${name%% (*}" ;;
      "Audio ("*)
        if [ "$audio_seen" = 0 ]; then
          short=Audio audio_seen=1
        else
          describe_thread BASS "$sched" "$policy" "$task"
          [ -n "${bass_count[$thread_desc]:-}" ] || bass_order+=("$thread_desc")
          bass_count[$thread_desc]=$((${bass_count[$thread_desc]:-0} + 1))
          continue
        fi
        ;;
    esac
  fi
  if [ -n "$short" ]; then
    describe_thread "$short" "$sched" "$policy" "$task"
    lines+="$(printf '%-6s  %s' "$short" "$thread_desc")"$'\n'
    [ "$short" != Update ] || [ "$policy" != 0 ] || baseline_nice="$nice"
  else
    other_names+=("$name") other_policies+=("$policy") other_nices+=("$nice") other_scheds+=("$sched")
  fi
done
for desc in "${bass_order[@]}"; do
  count="${bass_count[$desc]}"
  if [ "$count" = 1 ]; then
    lines+="$(printf '%-6s  %s' BASS "$desc")"$'\n'
  else
    lines+="$(printf '%-6s  %s× %s' BASS "$count" "$desc")"$'\n'
  fi
done
# Threads which tools made real-time, or reniced apart from the Update thread.
for i in "${!other_names[@]}"; do
  [ "${other_policies[$i]}" = 0 ] && [ "${other_nices[$i]}" = "${baseline_nice:-0}" ] ||
    others+="${other_names[$i]}: ${other_scheds[$i]}, "
done
for short in Update Draw Audio; do
  [[ $lines == *"$short "* ]] || missing+="$short "
done
[ -z "$others" ] || lines+="others  ${others%, }"$'\n'
detail="${lines%$'\n'}"
if [ "$missing" = "Update Draw Audio " ]; then
  report info "Game threads" "$detail
only the main thread (osu still starting, or single-threaded mode)"
else
  [ -z "$missing" ] || detail+=$'\n'"not found: ${missing% }"
  if [ -z "$default_slice" ]; then
    report ok "Game threads" "$detail"
  else
    report info "Game threads" "$detail" "${default_slice% } kept the default slice: a busy CPU can keep them waiting longer.
The patched osu-framework asks for 0.5 ms on Linux 6.12 and later"
  fi
fi

# The playback devices which osu has open, and the parameters the cards got.
found=0
for fd in "/proc/$pid"/fd/*; do
  target="$(readlink "$fd" 2>/dev/null || true)"
  [[ $target =~ ^/dev/snd/pcmC([0-9]+)D([0-9]+)p$ ]] || continue
  found=1
  card="${BASH_REMATCH[1]}" dev="${BASH_REMATCH[2]}"
  name="card $card, device $dev"
  params="$(read_file "/proc/asound/card$card/pcm${dev}p/sub0/hw_params")"
  rate="$(sed -n 's/^rate: \([0-9]*\).*/\1/p' <<<"$params")"
  period="$(sed -n 's/^period_size: //p' <<<"$params")"
  buffer="$(sed -n 's/^buffer_size: //p' <<<"$params")"
  if [ -z "$rate" ] || [ -z "$period" ] || [ -z "$buffer" ]; then
    report info Audio "$name: open, but not playing"
    continue
  fi
  ms() { awk -v f="$1" -v r="$rate" 'BEGIN { printf "%.2f ms", f * 1000 / r }'; }
  detail="$name, exclusive"$'\n'"$rate Hz, period $period frames ($(ms "$period")), buffer $buffer frames ($(ms "$buffer"))"
  # A USB card at full speed gets its audio in 1 ms packets instead of 125 µs ones, and behind
  # a USB 2.0 hub also waits for the hub's transaction translator.
  usb_dev="$(readlink -f "/sys/class/sound/card$card/device/.." 2>/dev/null || true)"
  usb_speed="$(read_file "$usb_dev/speed")"
  [ -z "$usb_speed" ] || detail+=$'\n'"USB $usb_speed Mbit/s, port ${usb_dev##*/}"
  differs=""
  for pair in "ALSAFORCE_RATE:$rate" "ALSAFORCE_PERIOD:$period" "ALSAFORCE_BUFFER:$buffer"; do
    want="$(env_of "${pair%%:*}")"
    [ -z "$want" ] || [ "$want" = "${pair#*:}" ] || differs+="${pair%%:*}=$want, the card got ${pair#*:}; "
  done
  if [ "$usb_speed" = 12 ] || [ "$usb_speed" = 1.5 ]; then
    report warn Audio "$detail"$'\n'"${differs:+${differs%; }$'\n'}at 12 Mbit/s the card gets audio in 1 ms packets instead of 125 µs ones, which adds up to about a millisecond (estimated)" \
      "plug it into another port, without the hub or dock (lsusb -t should show it at 480M)"
  elif [ -z "$differs" ]; then
    report ok Audio "$detail"
  else
    report warn Audio "$detail"$'\n'"${differs%; }" "the driver rounded the values to ones it supports: pick those in the launcher"
  fi
done
if [ "$found" = 0 ]; then
  report info Audio "no ALSA playback device open: osu plays through the sound server, which adds its own buffer" \
    "pick the card in the launcher, which gives it to osu alone"
fi

if grep -q libgamemodeauto "/proc/$pid/maps" 2>/dev/null; then
  report ok Gamemode "osu runs under gamemoderun"
else
  report info Gamemode "osu does not run under gamemoderun" "turn on Gamemode in the launcher"
fi
