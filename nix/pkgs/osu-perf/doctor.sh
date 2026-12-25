# Usage: osu-perf-doctor [--json] [--pid PID]
#        osu-perf-doctor --live [ARGS...]
#        osu-perf-doctor --watch [--slow US] [--all]
#        osu-perf-doctor --watch-sound
#
# Checks the system for settings which affect latency in osu, and a running osu
# (the first process named "osu!", or PID) for what it got. It only reads.
#
# With --json it prints the same checks as one line, a JSON array of
# {"section", "status": "ok"|"info"|"warn"|"tip", "name", "detail", "hint"}.
#
# With --live it builds and runs the live panel, which gets ARGS, and this script's path in
# $OSU_PERF_DOCTOR.
#
# With --watch it traces the compositor's page flips with bpftrace (as root) until Ctrl-C:
# flips that missed their refresh, took more than US microseconds in the kernel (default 500),
# did a FULL update or moved buffers, or came after new client buffers. --all prints every flip.
# Each display counts apart.
#
# With --watch-sound it traces the sound card and the thread of osu which feeds it, also as root,
# and says why the sound cut out.

usage() {
  echo "usage: osu-perf-doctor [--json] [--pid PID]" >&2
  echo "       osu-perf-doctor --live [ARGS...]" >&2
  echo "       osu-perf-doctor --watch [--slow US] [--all]" >&2
  echo "       osu-perf-doctor --watch-sound" >&2
  exit 2
}

# Prints the path of bpftrace. It comes with all of LLVM and clang (1.7 GiB), so it is fetched on its
# first use. Runs before sudo, as the user.
fetch_bpftrace() {
  echo "getting bpftrace: the first time, this downloads up to 1.7 GiB" >&2
  nix build --no-link --print-out-paths "$SELF_FLAKE#bpftrace^out" || {
    echo "osu-perf-doctor: cannot get bpftrace" >&2
    return 1
  }
}

# Prints the path of the live panel. It is compiled on its first use, so that the other checks do not
# need the Rust compiler.
build_live() {
  echo "getting the live view: the first time, this downloads the Rust compiler and takes some minutes" >&2
  nix build --no-link --print-out-paths "$SELF_FLAKE#live^out" || {
    echo "osu-perf-doctor: cannot build the live view" >&2
    return 1
  }
}

pid="" json=0
case "${1:-}" in
  --live)
    shift
    if [ -z "$HAS_LIVE" ]; then
      echo "osu-perf-doctor: no live view here, as the patched osu! is only built for x86_64" >&2
      exit 1
    fi
    live="$(build_live)" || exit 1
    exec env OSU_PERF_DOCTOR="$0" "$live/bin/osu-perf-live" "$@"
    ;;
  --watch)
    args=("$@")
    shift
    slow_us=500 all=0 bpftrace=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --all) all=1 ;;
        --slow)
          [[ ${2:-} =~ ^[0-9]+$ ]] || usage
          slow_us="$2"
          shift
          ;;
        --bpftrace) # from the call below
          bpftrace="${2:-}"
          shift
          ;;
        *) usage ;;
      esac
      shift
    done
    [ -n "$bpftrace" ] || bpftrace="$(fetch_bpftrace)" || exit 1
    if [ "$(id -u)" != 0 ]; then
      echo "--watch traces the kernel with bpftrace, which needs root: running it with sudo" >&2
      exec sudo -- "$0" "${args[@]}" --bpftrace "$bpftrace"
    fi
    prog="$(cat "$WATCH_BT")"
    amdgpu=0
    if [ -d /sys/module/amdgpu ]; then
      amdgpu=1
      prog+=$'\n'"$(cat "$WATCH_AMDGPU_BT")"
    fi
    # The names of the displays, such as DP-1, by card and CRTC index.
    names=""
    for card in /sys/class/drm/card*; do
      card="${card##*/card}"
      [[ $card =~ ^[0-9]+$ ]] || continue
      names+="$(awk -v card="$card" '
        { value = $0; sub(/^[^:=]*[:=] ?/, "", value); connector = /^\t/ ? connector : "" }
        /^crtc\[/ { crtcs[value] = count++ }
        /^connector\[/ { connector = value }
        /^\tcrtc=/ && connector != "" && value in crtcs {
          printf "\t@name[(int64)%d] = \"%s\";\n", card * 64 + crtcs[value], connector
        }' "/sys/kernel/debug/dri/$card/state" 2>/dev/null || true)"$'\n'
    done
    # The type of an empty map would be unknown.
    prog+=$'\nBEGIN\n{\n\t@name[(int64)-1] = "";\n'"$names}"
    exec "$bpftrace/bin/bpftrace" --no-warnings -B line -e "$prog" "$((slow_us * 1000))" "$all" "$amdgpu"
    ;;
  --watch-sound)
    case "$#:${2:-}" in
      1:) bpftrace="$(fetch_bpftrace)" || exit 1 ;;
      3:--bpftrace) bpftrace="$3" ;; # from the call below
      *) usage ;;
    esac
    if [ "$(id -u)" != 0 ]; then
      echo "--watch-sound traces the kernel with bpftrace, which needs root: running it with sudo" >&2
      exec sudo -- "$0" --watch-sound --bpftrace "$bpftrace"
    fi
    if [ ! -d /sys/module/snd_pcm ]; then
      echo "no sound card: the kernel module snd_pcm is not loaded" >&2
      exit 1
    fi
    exec "$bpftrace/bin/bpftrace" --no-warnings -B line "$WATCH_SOUND_BT"
    ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --json) json=1 ;;
    --pid)
      [[ ${2:-} =~ ^[0-9]+$ ]] || usage
      pid="$2"
      shift
      ;;
    *) usage ;;
  esac
  shift
done

if [ "$json" = 0 ] && [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  bold=$'\e[1m' dim=$'\e[2m' green=$'\e[32m' cyan=$'\e[36m' yellow=$'\e[33m' reset=$'\e[0m'
else
  bold="" dim="" green="" cyan="" yellow="" reset=""
fi

section_name="" json_items=""
section() {
  section_name="$1"
  [ "$json" = 1 ] || printf '\n%s%s%s\n' "$bold" "$1" "$reset"
}

# json_string TEXT: sets json_text to TEXT as a JSON string.
json_string() {
  local text="$1" code char escape
  escape="\\\\" text="${text//\\/"$escape"}"
  escape='\"' text="${text//\"/"$escape"}"
  escape='\n' text="${text//$'\n'/"$escape"}"
  escape='\t' text="${text//$'\t'/"$escape"}"
  if [[ $text == *[[:cntrl:]]* ]]; then
    for ((code = 1; code < 32; code++)); do
      printf -v escape '\\u%04x' "$code"
      printf -v char '%b' "\\x${escape: -2}"
      text="${text//"$char"/"$escape"}"
    done
  fi
  json_text="\"$text\""
}

# Prints the JSON array, if asked for. Names of devices and threads can hold bytes which are not
# UTF-8, for example when the kernel cuts a name to 15 bytes: "?" replaces them.
finish() {
  [ "$json" = 1 ] || return 0
  printf '[%s]\n' "${json_items%,}" | LC_ALL=C awk '{
    out = ""
    while ($0 != "") {
      if (match($0, /^([\x01-\x7f]|[\xc2-\xdf][\x80-\xbf]|\xe0[\xa0-\xbf][\x80-\xbf]|[\xe1-\xec\xee\xef][\x80-\xbf][\x80-\xbf]|\xed[\x80-\x9f][\x80-\xbf]|\xf0[\x90-\xbf][\x80-\xbf][\x80-\xbf]|[\xf1-\xf3][\x80-\xbf][\x80-\xbf][\x80-\xbf]|\xf4[\x80-\x8f][\x80-\xbf][\x80-\xbf])+/)) {
        out = out substr($0, 1, RLENGTH)
        $0 = substr($0, RLENGTH + 1)
      } else {
        out = out "?"
        $0 = substr($0, 2)
      }
    }
    print out
  }'
}

# report ok|info|warn|tip NAME DETAIL [HINT]: DETAIL and HINT can have more lines.
report() {
  local tag line first=1 key
  if [ "$json" = 1 ]; then
    line=""
    for key in "section:$section_name" "status:$1" "name:$2" "detail:$3" "hint:${4:-}"; do
      json_string "${key#*:}"
      line+="\"${key%%:*}\":$json_text,"
    done
    json_items+="{${line%,}},"
    return 0
  fi
  case "$1" in
    ok) tag="${green}ok  ${reset}" ;;
    info) tag="${cyan}info${reset}" ;;
    warn) tag="${yellow}warn${reset}" ;;
    tip) tag="${dim}tip ${reset}" ;;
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

if [ -z "$pid" ]; then
  for comm in /proc/[0-9]*/comm; do
    if [ "$(read_file "$comm")" = 'osu!' ]; then
      pid="${comm#/proc/}" pid="${pid%/comm}"
      break
    fi
  done
fi
[ -d "/proc/$pid" ] || pid=""
# Whether osu runs under gamemoderun: 1, 0, or empty if it does not run or is another user's.
under_gamemode=""
if [ -n "$pid" ] && maps="$(cat "/proc/$pid/maps" 2>/dev/null)"; then
  if [[ $maps == *libgamemodeauto* ]]; then under_gamemode=1; else under_gamemode=0; fi
fi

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

# Without osu, it is right to clock down, and Gamemode only changes it while osu runs.
if [ -n "$pid" ]; then clocks_down=warn later=""; else clocks_down=info later=". Check again while osu runs: Gamemode can change it"; fi

drivers="" cpu_slow=0
if [ -d /sys/devices/system/cpu/cpufreq ]; then
  # Not every driver has every file.
  uniq_of() { { cat /sys/devices/system/cpu/cpufreq/policy*/"$1" 2>/dev/null || true; } | sort -u | paste -sd/; }
  drivers="$(uniq_of scaling_driver)" governors="$(uniq_of scaling_governor)" epps="$(uniq_of energy_performance_preference)"
  detail="$drivers with the $governors governor${epps:+, energy preference $epps}"
  hint="while osu runs: echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor"
  # intel_pstate and amd-pstate-epp pick the clock themselves under "powersave",
  # by the energy preference; other drivers run at the lowest clock.
  if [[ /$governors/ == */powersave/* ]] && [[ $drivers != intel_pstate && $drivers != amd-pstate-epp ]]; then
    report warn "CPU clocks" "$detail: the CPU stays at its lowest clock" "$hint"
    cpu_slow=1
  elif [[ /$epps/ == */power/* || /$epps/ == */balance_power/* ]]; then
    report warn "CPU clocks" "$detail: the CPU clocks up slowly, so short bursts of work take longer" "$hint"
    cpu_slow=1
  elif [ "$governors" = performance ]; then
    report ok "CPU clocks" "$detail"
  elif [[ $drivers == intel_pstate || $drivers == amd-pstate-epp ]]; then
    report info "CPU clocks" "$detail: the CPU picks its clock itself" "$hint"
  elif [ -n "$governors" ]; then
    report "$clocks_down" "CPU clocks" "$detail: the CPU clocks down while idle and up under load$later" "$hint"
    cpu_slow=1
  fi
fi

# amdgpu's power level. With frame pacing the GPU idles between frames and
# clocks down, so each frame takes longer on it. Do not recommend profile_peak: it also
# turns off clock gating, and an idle laptop used 13 W with it instead of 4 W.
for file in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
  [ -r "$file" ] || continue
  card="${file#/sys/class/drm/}" card="${card%%/*}"
  level="$(read_file "$file")"
  if [ "$level" = auto ]; then
    report "$clocks_down" "GPU clocks" "$card: auto. With frame pacing the GPU idles between frames and can clock down,
so each frame takes longer on it$later" "while osu runs: echo high | sudo tee $file
afterwards: echo auto | sudo tee $file"
  else
    report ok "GPU clocks" "$card: $level"
  fi
done

for supply in /sys/class/power_supply/*/; do
  # The batteries of mice and headsets have the scope "Device".
  if [ "$(read_file "${supply}type")" = Battery ] && [ "$(read_file "${supply}scope")" != Device ]; then
    if [ "$(read_file "${supply}status")" = Discharging ]; then
      report warn Power "on battery: many laptops then limit the CPU and the GPU, so frames take longer" "plug in the charger"
    else
      report ok Power "plugged in"
    fi
    break
  fi
done

# Near its limit, a chip clocks down. The first sensor of these drivers is the whole chip.
heat="" hot=""
for file in /sys/class/hwmon/hwmon*/name; do
  case "$(read_file "$file")" in
    k10temp | zenpower | coretemp) chip=CPU ;;
    amdgpu | xe | i915 | nouveau) chip=GPU ;;
    *) continue ;;
  esac
  value="$(read_file "${file%/name}/temp1_input")"
  [ -n "$value" ] || continue
  limit="$(read_file "${file%/name}/temp1_crit")"
  limit="${limit:-95000}"
  heat+="${heat:+, }$chip $((value / 1000)) °C"
  if [ "$value" -ge $((limit - 5000)) ]; then hot+="${hot:+ and the }$chip"; fi
done
if [ -n "$hot" ]; then
  report warn Temperatures "$heat: the $hot can clock down from the heat, so frames take longer" \
    "check the fans, and that nothing blocks the air"
elif [ -n "$heat" ] && [ -z "$pid" ]; then
  report ok Temperatures "$heat now. Check again after some maps, when it is warm"
elif [ -n "$heat" ]; then
  report ok Temperatures "$heat"
fi

# Prints "section.key=value" for the lines of gamemode.ini files, read as gamemode does (with
# inih): a comment starts with ; or #, or with " ;" after a value, and an indented line is
# another value of the key before it.
gamemode_ini() {
  awk '
    function put(key, value) {
      sub(/[ \t]+;.*/, "", value)
      # gamemode ignores numbers which it cannot parse.
      if (key == "general.renice" && value !~ /^[+-]?[0-9]+$/) return
      if (key == "general.igpu_power_threshold" && value !~ /^[+-]?([0-9]+[.]?[0-9]*|[.][0-9]+)([eE][+-]?[0-9]+)?$/) return
      print key "=" value
    }
    FNR == 1 { section = name = "" }
    { indented = /^[ \t]/; gsub(/^[ \t]+|[ \t\r]+$/, "") }
    /^$/ || /^[;#]/ { next }
    indented && name != "" { put(section "." name, $0); next }
    /^\[/ { if (match($0, /\]/)) { section = substr($0, 2, RSTART - 2); name = "" }; next }
    match($0, /[=:]/) {
      name = substr($0, 1, RSTART - 1)
      value = substr($0, RSTART + 1)
      sub(/[ \t]+$/, "", name)
      sub(/^[ \t]+/, "", value)
      put(section "." name, value)
    }' "$@"
}

governor=""
pinning=off # how gamemode pins osu to cores: off, auto, or list
gamemode_user_ini="${XDG_CONFIG_HOME:-$HOME/.config}/gamemode.ini"
gamemoderun="$(command -v gamemoderun || true)"
if [ -z "$gamemoderun" ] && [ "$under_gamemode" != 1 ]; then
  report info Gamemode "not installed. It is optional: it can raise the CPU clocks while osu runs"
else
  # Later files override earlier ones: the package's, the system's, the user's, and the one in
  # the directory of gamemoded, which is the home directory under systemd.
  files=()
  [ -z "$gamemoderun" ] || gamemoderun="$(readlink -f "$gamemoderun")"
  for file in "${gamemoderun%/bin/*}/share/gamemode/gamemode.ini" /etc/gamemode.ini "$gamemode_user_ini" "$HOME/gamemode.ini"; do
    [ ! -r "$file" ] || files+=("$file")
  done
  declare -A gm=()
  if [ "${#files[@]}" -gt 0 ]; then
    while IFS= read -r line; do gm[${line%%=*}]="${line#*=}"; done < <(gamemode_ini "${files[@]}")
  fi
  renice="${gm[general.renice]:-0}" governor="${gm[general.desiredgov]:-performance}"
  pin="${gm[cpu.pin_cores]:-}" park="${gm[cpu.park_cores]:-}"
  [[ ${park,,} != no && ${park,,} != false && $park != 0 ]] || park=""
  case "${pin,,}" in
    no | false | 0) ;;
    yes | true | 1) pinning=auto park="" ;;
    # Pinning is the default, unless parking (taking the other cores offline) is on.
    "") [ -n "$park" ] || pinning=auto ;;
    *) pinning=list park="" ;;
  esac
  if [ -z "$pin" ]; then
    if [ -n "$park" ]; then pin="no (park_cores replaces it)"; else pin="yes (default)"; fi
  fi
  status=ok
  detail="renice=$renice, desiredgov=$governor, pin_cores=$pin${park:+, park_cores=$park}"
  notes="" ini_general="" ini_cpu="" hint=""

  # When all cores are the same, gamemode lets osu use all of them, so there is nothing to tell.
  if [ "$pinning" = auto ]; then
    l3_sizes="$({ cat /sys/devices/system/cpu/cpu[0-9]*/cache/index3/size 2>/dev/null || true; } | sort -u | wc -l)"
    clocks="$({ cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq 2>/dev/null || true; } | sort -n |
      awk 'NR == 1 { min = $1 } { max = $1 } END { print !NR ? "unknown" : min * 1.1 < max ? "mixed" : "same" }')"
    if [ -e /sys/devices/cpu_core/cpus ] || [ "$l3_sizes" -gt 1 ] || [ "$clocks" = mixed ]; then
      status=info
      notes+=$'\n'"pin_cores: this CPU has different kinds of cores, and gamemode lets osu use only those which it takes for the best"
    elif [ "$clocks" = unknown ]; then
      # gamemode issue 582.
      status=warn
      notes+=$'\n'"pin_cores: gamemode picks the cores which osu may use by their clocks. This system does not report
the clocks, so gamemode can pin osu to a few random cores"
    fi
    [ "$status" = ok ] || ini_cpu=$'\n[cpu]\npin_cores=no'
  fi

  # gamemode compares the energy use of the "uncore" domain (the integrated GPU) with "core".
  has_uncore=0 energy_readable=1
  for domain in /sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:*; do
    case "$(read_file "$domain/name")" in
      uncore) has_uncore=1 ;;
      core) ;;
      *) continue ;;
    esac
    [ -r "$domain/energy_uj" ] || energy_readable=0
  done
  if [ "$has_uncore" = 1 ]; then
    igpu_governor="${gm[general.igpu_desiredgov]:-powersave}" threshold="${gm[general.igpu_power_threshold]:-0.3}"
    detail+=", igpu_desiredgov=$igpu_governor, igpu_power_threshold=$threshold"
    # gamemode's code turns a negative threshold, its documented way to turn the rule off, into 1.
    # Only 10000 and more turn it off.
    limit="$(awk -v t="$threshold" 'BEGIN { if (t < 0) print 1; else if (t < 10000) print t }')"
    if [ -z "$limit" ] || [ "$igpu_governor" = "$governor" ]; then
      :
    elif [ "$energy_readable" = 0 ]; then
      notes+=$'\n'"igpu_desiredgov: has no effect, as only root can read the energy use here"
    else
      ini_general=$'\n[general]\nigpu_desiredgov='"$governor"
      notes+=$'\n'"igpu_desiredgov: gamemode switches the CPU to $igpu_governor when the integrated GPU uses more than $limit times the energy of the CPU cores"
      [[ $threshold != -* ]] || notes+=$'\n'"igpu_power_threshold: a negative value does not turn this off, but 10000 does"
      if [ "$igpu_governor" = powersave ] && [ -n "$drivers" ] && [ "$drivers" != intel_pstate ]; then
        status=warn
        notes+=$'\n'"with $drivers, powersave is the lowest clock"
      else
        [ "$status" = warn ] || status=info
      fi
    fi
  fi
  [ -z "$ini_general$ini_cpu" ] || hint="add to $gamemode_user_ini:$ini_general$ini_cpu"
  if [[ ! $renice =~ ^\+?0*([1-9]|1[0-9]|20)$ ]]; then
    [ "$status" = warn ] || status=info
    notes+=$'\n'"renice: osu keeps the nice value of the other programs"
    hint="renice=10 in the [general] section gives osu nice -10, so other programs take less CPU from it${hint:+$'\n'$hint}"
  fi
  # Without gamemode, its settings do not apply to osu.
  [ "$under_gamemode" = 0 ] || report "$status" Gamemode "$detail$notes" "$hint"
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

# Tools which tint the screen in the evening. Reported to stop direct scanout on some systems. niri
# tints in the display hardware, which should not stop it. Nix wraps some as .NAME-wrapped, and
# comm has at most 15 characters.
for comm in /proc/[0-9]*/comm; do
  tint="$(read_file "$comm")"
  case "$tint" in
    gammastep | redshift | wlsunset | hyprsunset | sunsetr) ;;
    .gammastep-wrap* | .redshift-wrapp*) tint="${tint#.}" tint="${tint%%-*}" ;;
    *) continue ;;
  esac
  report info "Night light" "$tint runs. On some systems, it stops direct scanout, so the compositor draws each frame of osu again" \
    "if \`osu-perf doctor --live\` shows no direct scanout, stop $tint while you play"
  break
done

# The scheduling policy of niri's main thread, which starts each frame and handles the input.
# With more than one niri, the one of this terminal: its socket is niri.DISPLAY.PID.sock.
own="${NIRI_SOCKET:-}"
own="${own%.sock}"
for comm in "/proc/${own##*.}/comm" /proc/[0-9]*/comm; do
  case "$(read_file "$comm")" in
    niri | .niri-wrapped) ;;
    *) continue ;;
  esac
  niri="${comm%/comm}"
  # Not its clients, such as "niri msg".
  mapfile -d "" -t args < <(read_file "$niri/cmdline")
  [ "${args[1]:-}" != msg ] || continue
  stat="$(read_file "$niri/stat")"
  read -ra fields <<<"${stat##*) }"
  case "${fields[38]:-}" in
    "") ;;
    1 | 2 | 6)
      report ok "niri priority" "real-time: other programs do not delay its frames when the CPU is busy"
      ;;
    *)
      report info "niri priority" "normal: on a busy CPU, other programs can delay its frames" \
        "to try real-time priority until niri restarts: sudo chrt -R -r -p 5 ${niri#/proc/} (how much it helps is not measured)"
      ;;
  esac
  break
done

# SDL3 reads SDL_VIDEO_DRIVER, and the SDL2 name SDL_VIDEODRIVER only when the first one is unset.
# Of a list such as "x11,wayland", the first driver which starts wins.
if [ -n "${SDL_VIDEO_DRIVER+x}" ]; then
  sdl_var=SDL_VIDEO_DRIVER sdl_driver="$SDL_VIDEO_DRIVER"
else
  sdl_var=SDL_VIDEODRIVER sdl_driver="${SDL_VIDEODRIVER:-}"
fi
if [ -n "${WAYLAND_DISPLAY:-}" ] && [ "${sdl_driver%%,*}" != x11 ]; then
  report ok Session "Wayland: frame pacing can work"
elif [ -n "${WAYLAND_DISPLAY:-}" ]; then
  report warn Session "Wayland, but $sdl_var asks for X11: frame pacing works only on Wayland" "unset $sdl_var for osu"
elif [ -n "${SSH_CONNECTION:-}" ]; then
  report info Session "not known over SSH: run this in a terminal on the desktop to check it"
else
  report info Session "not Wayland: frame pacing works only on Wayland"
fi

# Looks for the socket, as pw-dump would bring all of PipeWire and ffmpeg (640 MiB).
if [ -S "${PIPEWIRE_RUNTIME_DIR:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}}/pipewire-0" ]; then
  report ok PipeWire "runs: the launcher can take a card from it while osu plays"
else
  report info PipeWire "not running: the launcher only checks that the card is free"
fi

# USB devices at full or low speed (12 or 1.5 Mbit/s) behind a high speed (USB 2.0) hub go
# through its transaction translator: the host starts each transfer in one 125 µs microframe
# and collects the data 2-3 microframes later. The hub passes high speed devices straight through.
# plural N ONE MANY: "N ONE" or "N MANY".
plural() { if [ "$1" = 1 ]; then echo "$1 $2"; else echo "$1 $3"; fi; }
# usb_describe DEV: sets usb_label, usb_port, usb_speed and usb_tt (1 behind a translator).
usb_describe() {
  usb_port="${1##*/}"
  usb_speed="$(read_file "$1/speed")"
  usb_label="$(read_file "$1/product")"
  usb_label="${usb_label#"${usb_label%%[![:space:]]*}"}"
  [ -n "$usb_label" ] || usb_label="$(read_file "$1/idVendor"):$(read_file "$1/idProduct")"
  usb_tt=0
  if [[ $usb_port == *.* ]] && { [ "$usb_speed" = 12 ] || [ "$usb_speed" = 1.5 ]; } &&
    [ "$(read_file "/sys/bus/usb/devices/${usb_port%.*}/speed")" = 480 ]; then
    usb_tt=1
  fi
}
# usb_mark BAD: a mark for a device line, "!" if BAD is 1, else "✓".
usb_mark() { if [ "$1" = 1 ]; then echo "$yellow!$reset"; else echo "$green✓$reset"; fi; }
# usb_where: "port P" plus how it is connected.
usb_where() {
  if [[ $usb_port != *.* ]]; then
    echo "port $usb_port, no hub"
  elif [ "$usb_tt" = 1 ]; then
    echo "port $usb_port, behind a USB 2.0 hub, which delays it"
  else
    echo "port $usb_port, behind a hub, which passes it straight through"
  fi
}

# has_bits FILE MASK: whether the lowest 64 bits in a capabilities file of an input device have MASK.
has_bits() {
  local word
  word="$(read_file "$1")"
  word="${word##* }"
  [[ $word =~ ^[0-9a-f]+$ ]] && (((16#$word & $2) == $2))
}
# Whether the input device types letters (Z) or moves a pointer (X and Y). Headphone adapters and
# headsets have one too, for their volume buttons.
is_played_with() {
  has_bits "$1/capabilities/key" $((1 << 44)) || has_bits "$1/capabilities/rel" 3 || has_bits "$1/capabilities/abs" 3
}

# Keyboards, mice and keypads.
lines="" slow="" count=0 slow_count=0
for dev in /sys/bus/usb/devices/[0-9]*-*; do
  [[ ${dev##*/} != *:* ]] || continue
  has_input=0
  for input in "$dev/${dev##*/}":*/*/input/input*; do
    ! is_played_with "$input" || { has_input=1; break; }
  done
  [ "$has_input" = 1 ] || continue
  usb_describe "$dev"
  case "$usb_speed" in
    1.5) polls="polls at 100 Hz at most" ;;
    12) polls="polls at 1 kHz at most" ;;
    *) polls="can poll at up to 8 kHz" ;;
  esac
  lines+="$(usb_mark "$usb_tt") $usb_label: $usb_speed Mbit/s ($polls), $(usb_where)"$'\n'
  count=$((count + 1))
  if [ "$usb_tt" = 1 ]; then
    lines+="    each key press or click arrives about 0.1-0.4 ms later (estimated)"$'\n'
    slow+="$usb_label, " slow_count=$((slow_count + 1))
  fi
done
if [ -n "$slow" ]; then
  report info "USB input" "$slow_count of $count keyboards, mice and keypads behind a USB 2.0 hub"$'\n'"${lines%$'\n'}" "if you play with ${slow%, }, plug it into a port without a hub (lsusb -t: right under a root_hub)"
elif [ -n "$lines" ]; then
  report ok "USB input" "$(plural "$count" "keyboard, mouse or keypad, not delayed by a hub" "keyboards, mice and keypads, none delayed by a hub")"$'\n'"${lines%$'\n'}"
fi

# USB sound cards. At high speed (480 Mbit/s) they get audio in 125 µs packets, at full speed
# in 1 ms packets, which adds up to about a millisecond.
lines="" slow="" count=0 slow_count=0
for card in /sys/class/sound/card[0-9]*; do
  dev="$(readlink -f "$card/device/.." 2>/dev/null || true)"
  [ -f "$dev/speed" ] || continue
  usb_describe "$dev"
  case "$usb_speed" in
    12 | 1.5) packets="1 ms packets" slow+="$usb_label, " slow_count=$((slow_count + 1)) ;;
    *) packets="125 µs packets" ;;
  esac
  bad=0
  [ "$packets" != "1 ms packets" ] || bad=1
  lines+="$(usb_mark "$bad") $usb_label: $usb_speed Mbit/s ($packets), $(usb_where)"$'\n'
  [ "$bad" = 0 ] || lines+="    its sound comes about a millisecond later than at 480 Mbit/s (estimated)"$'\n'
  count=$((count + 1))
done
if [ -n "$slow" ]; then
  report warn "USB audio" "$(plural "$count" "sound card, at full speed" "sound cards, $slow_count at full speed")"$'\n'"${lines%$'\n'}" "plug ${slow%, } into another port, without the hub or dock (it should show 480 Mbit/s). If it stays at 12, the card itself supports only USB 1 speed"
elif [ -n "$lines" ]; then
  report ok "USB audio" "$(plural "$count" "sound card, at high speed" "sound cards, all at high speed")"$'\n'"${lines%$'\n'}"
fi

# What this cannot see, with hints for checking it by hand.
not_checked() {
  section "Not checked here"
  [ -z "$HAS_LIVE" ] || report tip Compositor "whether osu is shown directly (direct scanout), without the compositor drawing it first" \
    "\`osu-perf doctor --live\` counts it for each frame on niri"
  report tip "Keyboard, keypad, mouse" "their own settings: polling rate, and the actuation point of analog keys" \
    "set them in the device's own app; a shallow actuation point sends the press before the key bottoms out"
  [ -z "$HAS_LIVE" ] || report tip "Hit sounds" "if the sound files of the skin or map start with silence, each click sounds late" \
    "\`osu-perf doctor --live\` checks the files which osu plays (with Frame log on)"
  report tip "After the sound card" "wired headphones add nothing; speakers with built-in processing a few ms; Bluetooth tens of ms"
  report tip Display "response time and overdrive" "set them in the monitor's menu"
  report tip "The whole chain" "from key press to sound, the real delay" \
    "record the key's click and the hit sound with a phone held close to both; the gap between them is the delay"
}

# --- a running osu ----------------------------------------------------------

if [ -z "$pid" ]; then
  section osu
  report info "Not running" "start osu and run this again to check what it got"
  not_checked
  finish
  exit 0
fi
section "osu (pid $pid)"

environ="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null || true)"
env_of() { sed -n "s/^$1=//p" <<<"$environ"; }
if [ -z "$environ" ]; then
  report info Variables "cannot read them (another user's process?)"
else
  none="none of the launcher's"
  set_vars="$({ grep -aE '^(OSU_FRAMEWORK_(MAXIMUM_FPS|KEY_DELAY|LATE_CURSOR|FRAME_PACING|FRAME_PACING_MAX_SLOTS|FRAME_PACING_DEADLINE|FRAME_PACING_WAKE_UPDATE|FRAME_LOG|GPU_FENCE)|ALSAFORCE_(RATE|PERIOD|BUFFER)|SDL_VIDEO_?DRIVER)=' <<<"$environ" || true; } | paste -sd' ')"
  set_vars="${set_vars//"=$HOME/"/"=~/"}"
  if grep -q '^SDL_VIDEO_DRIVER=' <<<"$environ"; then
    osu_driver="$(env_of SDL_VIDEO_DRIVER)"
  else
    osu_driver="$(env_of SDL_VIDEODRIVER)"
  fi
  if [ -n "$(env_of WAYLAND_DISPLAY)" ] && [ "${osu_driver%%,*}" != x11 ]; then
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
lines="" default_slice="" short_slice=0 missing="" others="" baseline_nice="" main_nice="" lost_nice=""
declare -A bass_count=()
core_names=() core_lists=()
bass_order=() other_names=() other_policies=() other_nices=() other_scheds=()

# Sets thread_desc to "SCHED, slice N ms" for TASK, and notes NAME in default_slice
# when a normal policy thread kept the default slice.
describe_thread() { # NAME SCHED POLICY TASK
  local slice
  # The slice is a setting of the normal scheduler; real-time threads do not use it.
  case "$3" in
    1 | 2 | 6)
      thread_desc="$2 (real-time)"
      return
      ;;
  esac
  slice="$(sed -n 's/^se\.slice[[:space:]]*:[[:space:]]*//p' "$4/sched" 2>/dev/null || true)"
  if [ -n "$slice" ]; then
    thread_desc="$2, slice $(awk -v s="$slice" 'BEGIN { printf "%.2f ms", s / 1e6 }')"
    [ "$3" != 0 ] || [ "$slice" -gt 500000 ] || short_slice=1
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
    if [ "$short" != Audio ]; then
      core_names+=("$short")
      core_lists+=("$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "$task/status" 2>/dev/null || true)")
    fi
    if [ "$policy" = 0 ]; then
      case "$short" in
        Input) main_nice="$nice" ;;
        Update) baseline_nice="$nice" ;;
      esac
      # The main thread (Input) starts the others, which inherit its nice value.
      [ "$short" = Input ] || [ -z "$main_nice" ] || [ "$nice" -le "$main_nice" ] || lost_nice+="$short "
    fi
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
# Threads which tools made real-time, or reniced apart from the main and Update threads.
for i in "${!other_names[@]}"; do
  [ "${other_policies[$i]}" = 0 ] &&
    { [ "${other_nices[$i]}" = "${main_nice:-0}" ] || [ "${other_nices[$i]}" = "${baseline_nice:-0}" ]; } ||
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
  hint=""
  if [ -n "$default_slice" ] && [ "$short_slice" = 0 ]; then
    # No thread asked for a slice: a build without the patch, such as the official osu.
    hint+="this osu build keeps the default slice; the launcher's source build asks for 0.5 ms, so a busy CPU keeps its game threads waiting less"$'\n'
  elif [ -n "$default_slice" ]; then
    hint+="${default_slice% } kept the default slice: a busy CPU can keep them waiting longer."$'\n'"The patched osu-framework asks for 0.5 ms on Linux 6.12 and later"$'\n'
  fi
  [ -z "$lost_nice" ] ||
    hint+="${lost_nice% } did not get the main thread's nice $main_nice (from gamemode's renice)"$'\n'
  if [ -z "$hint" ]; then
    report ok "Game threads" "$detail"
  else
    report info "Game threads" "$detail" "${hint%$'\n'}"
  fi
fi

# The CPUs which the threads may use.
# expand_cpus LIST: sets cpus to the numbers in a list such as "0-7,16".
expand_cpus() {
  local ranges range i
  cpus=()
  IFS=, read -ra ranges <<<"$1"
  for range in "${ranges[@]}"; do
    for ((i = ${range%-*}; i <= ${range#*-}; i++)); do cpus+=("$i"); done
  done
}
online_list="$(read_file /sys/devices/system/cpu/online)"
expand_cpus "$online_list"
online_cpus=("${cpus[@]}")
declare -A is_online=()
for cpu in "${online_cpus[@]}"; do is_online[$cpu]=1; done
total="${#online_cpus[@]}" fewest="$total" same=1 lines=""
for i in "${!core_names[@]}"; do
  [ -n "${core_lists[$i]}" ] || continue
  # The list can also have CPUs which are not online.
  expand_cpus "${core_lists[$i]}"
  count=0
  for cpu in "${cpus[@]}"; do [ -z "${is_online[$cpu]:-}" ] || count=$((count + 1)); done
  [ "$count" -ge "$fewest" ] || fewest="$count"
  [ "${core_lists[$i]}" = "${core_lists[0]}" ] || same=0
  lines+="$(printf '%-6s  %s of %s CPUs: %s' "${core_names[$i]}" "$count" "$total" "${core_lists[$i]}")"$'\n'
done
if [ -z "$lines" ]; then
  report info "CPU cores" "cannot read which ones osu may use"
elif [ "$fewest" = "$total" ]; then
  report ok "CPU cores" "osu may use all $total CPUs"
else
  if [ "$same" = 1 ]; then
    detail="osu may use only $fewest of $total CPUs: ${core_lists[0]}"
  else
    detail="osu may not use all CPUs"$'\n'"${lines%$'\n'}"
  fi
  if [ "$under_gamemode" = 1 ] && [ "$pinning" != off ]; then
    hint="gamemode's pin_cores does this. Add to $gamemode_user_ini:"$'\n[cpu]\npin_cores=no'
  else
    hint="something limits it: taskset, a cgroup, or the command prefix in the launcher"
  fi
  # Hybrid CPUs have fast and slow cores, and some X3D CPUs have more L3 cache on one half.
  mixed=0
  [ ! -e /sys/devices/cpu_atom ] || mixed=1
  l3_sizes="$({ cat /sys/devices/system/cpu/cpu[0-9]*/cache/index3/size 2>/dev/null || true; } | sort -u | wc -l)"
  [ "$l3_sizes" -le 1 ] || mixed=1
  if [ "$mixed" = 1 ] && [ "$fewest" -ge 8 ]; then
    report info "CPU cores" "$detail
this CPU has different kinds of cores, so this can be on purpose" "$hint"
  else
    report warn "CPU cores" "$detail
osu's threads and other programs share these, so a thread can wait for a free one" "$hint"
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
  usb_speed=""
  if [ -f "$usb_dev/speed" ]; then
    usb_describe "$usb_dev"
    case "$usb_speed" in
      12 | 1.5) packets="1 ms packets" ;;
      *) packets="125 µs packets" ;;
    esac
    detail+=$'\n'"$usb_label, USB $usb_speed Mbit/s ($packets), $(usb_where)"
  fi
  differs=""
  for pair in "ALSAFORCE_RATE:$rate" "ALSAFORCE_PERIOD:$period" "ALSAFORCE_BUFFER:$buffer"; do
    want="$(env_of "${pair%%:*}")"
    [ -z "$want" ] || [ "$want" = "${pair#*:}" ] || differs+="${pair%%:*}=$want, the card got ${pair#*:}; "
  done
  if [ "$usb_speed" = 12 ] || [ "$usb_speed" = 1.5 ]; then
    report warn Audio "$detail"$'\n'"${differs:+${differs%; }$'\n'}at 12 Mbit/s the card gets audio in 1 ms packets instead of 125 µs ones, which adds up to about a millisecond (estimated)" \
      "plug it into another port, without the hub or dock (lsusb -t should show it at 480M). If it stays at 12M, the card itself supports only USB 1 speed"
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

case "$under_gamemode" in
  1) report ok Gamemode "osu runs under gamemoderun" ;;
  0)
    if [ -z "$gamemoderun" ]; then
      : # reported above
    elif [ "$cpu_slow" = 1 ] && [ "$governor" = performance ]; then
      report info Gamemode "osu runs without it. It sets the performance governor while osu runs, see CPU clocks" \
        "turn on Gamemode in the launcher, under Extras"
    else
      report info Gamemode "osu runs without it"
    fi
    ;;
  *) report info Gamemode "cannot tell if osu runs under gamemoderun (another user's process?)" ;;
esac

not_checked
finish
