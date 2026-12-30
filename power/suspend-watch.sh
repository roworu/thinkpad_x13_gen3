#!/usr/bin/env bash
# log every suspend while you use the lid; ctrl+c prints the totals.
#   ./suspend-watch.sh [logfile]
set -uo pipefail

LOG="${1:-$HOME/.local/state/suspend-watch.log}"
STATS=/sys/power/suspend_stats
SUPPLY=/sys/class/power_supply
# not total_hw_sleep: that one wraps every 4295 s
DEEP=/sys/devices/system/cpu/cpuidle/low_power_idle_system_residency_us
LID=/proc/acpi/button/lid/LID/state

oks=0 fails=0

rd() { cat "$1" 2>/dev/null; }
log() { printf '%(%F %T)T  %s\n' -1 "$*" | tee -a "$LOG"; }

# uptime in 1/100 s; it counts time asleep, the loop's own sleep does not
now() { local t _; read -r t _ < /proc/uptime; echo "${t/./}"; }

# name of the irq that ended the last sleep; acpi = lid, power button, charger
wake_irq() {
  local irq
  irq="$(rd /sys/power/pm_wakeup_irq)"
  [[ -n "$irq" ]] || { echo unknown; return; }
  awk -v i="$irq:" '$1 == i {print $NF}' /proc/interrupts
}

# read the counters into the variables named by prefix $1
snap() {
  printf -v "$1_t" %s "$(now)"
  printf -v "$1_ok" %s "$(rd "$STATS/success")"
  printf -v "$1_fail" %s "$(rd "$STATS/fail")"
  printf -v "$1_hw" %s "$(rd "$DEEP")"
  printf -v "$1_bat" %s "$(rd "$SUPPLY/BAT0/capacity")"
  printf -v "$1_lid" %s "$(awk '{print $2}' "$LID")"
}

totals() {
  echo
  log "stop: $oks ok, $fails failed"
  exit 0
}

[[ -r "$STATS/success" ]] || { echo "no $STATS on this kernel" >&2; exit 1; }
[[ -r "$LID" ]] || { echo "no lid state at $LID" >&2; exit 1; }
mkdir -p "$(dirname "$LOG")"
trap totals INT TERM

log "start: kernel $(uname -r), log $LOG"
snap old
while sleep 1; do
  snap new
  [[ "$new_lid" == "$old_lid" ]] || log "lid $new_lid"
  if (( new_fail > old_fail )); then
    fails=$((fails + new_fail - old_fail))
    log "FAIL x$((new_fail - old_fail)): step $(rd "$STATS/last_failed_step"), dev $(rd "$STATS/last_failed_dev"), errno $(rd "$STATS/last_failed_errno")"
  fi
  if (( new_ok > old_ok )); then
    oks=$((oks + new_ok - old_ok))
    slept=$(( (new_t - old_t) / 100 - 1 ))
    deep=$(( (new_hw - old_hw) / 1000000 ))
    log "ok x$((new_ok - old_ok)): slept ${slept}s, deep ${deep}s, woken by $(wake_irq), battery $old_bat% -> $new_bat%, charger $(rd "$SUPPLY/AC/online")"
  fi
  snap old
done
