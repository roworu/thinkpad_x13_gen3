#!/usr/bin/env bash
# host fixes that only prove they hold after a reboot: thunderbolt wakeup
# off (failed suspends), battery charge limit, zram size + swap sysctls.
#   sudo ./reboot-fixes.sh apply              install, apply what can be applied now
#   ./reboot-fixes.sh verify                  after the reboot: did every fix hold?
#   sudo ./reboot-fixes.sh suspend-test [n]   n suspend/resume cycles (default 3)
set -uo pipefail

LIMIT=80
WAKE_DEVS="0000:00:0d.0|0000:00:0d.2|0000:00:0d.3"  # thunderbolt xhci + 2 nhi
BAT=/sys/class/power_supply/BAT0/charge_control_end_threshold
RULE=/etc/udev/rules.d/99-thunderbolt-nowake.rules
UNIT=/etc/systemd/system/battery-charge-limit.service
ZRAM=/etc/systemd/zram-generator.conf.d/90-zram-size.conf
SYSCTL=/etc/sysctl.d/99-zram-swap.conf
STATS=/sys/power/suspend_stats

fails=0

ok() { printf '  [ ok ] %s\n' "$*"; }
bad() { printf '  [fail] %s\n' "$*"; fails=$((fails + 1)); }
info() { printf '  [info] %s\n' "$*"; }
rd() { cat "$1" 2>/dev/null; }

# ok when $2 equals $3, else fail
expect() {
  if [[ "$2" == "$3" ]]; then ok "$1: $2"; else bad "$1: ${2:-missing}, want $3"; fi
}

# exit unless root; $1 names the subcommand for the hint
need_root() {
  [[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $1" >&2; exit 1; }
}

# install every fix and apply the ones that work without a reboot
apply() {
  local d
  need_root apply
  set -e

  # bind too: the thunderbolt driver turns wakeup back on when it probes
  cat > "$RULE" <<EOF
# early wakes from these made half the suspends fail with EBUSY
ACTION=="add|bind", SUBSYSTEM=="pci", KERNEL=="$WAKE_DEVS", ATTR{power/wakeup}="disabled"
EOF
  for d in ${WAKE_DEVS//|/ }; do
    echo disabled > "/sys/bus/pci/devices/$d/power/wakeup"
  done

  # the ec lost the limit once, so set it on every boot
  cat > "$UNIT" <<EOF
[Unit]
Description=Battery charge limit
After=multi-user.target
ConditionPathExists=$BAT

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo $LIMIT > $BAT'

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now battery-charge-limit.service

  # drop-in overrides the 64G in zram-generator.conf; resizes at next boot
  mkdir -p "${ZRAM%/*}"
  printf '[zram0]\nzram-size = ram\n' > "$ZRAM"

  # tuned reapplies sysctl.d after its profile (reapply_sysctl=1), so these
  # win over throughput-performance's swappiness=10
  cat > "$SYSCTL" <<EOF
# zram swap is cheap: swap early, one page at a time
vm.swappiness = 180
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
EOF
  sysctl -q -p "$SYSCTL"

  echo "Applied. Reboot, then run: $0 verify"
}

# check after a reboot that every fix is still in place
verify() {
  local f d newest mem size fail succ v

  echo "Installed:"
  for f in "$RULE" "$UNIT" "$ZRAM" "$SYSCTL"; do
    if [[ -f "$f" ]]; then ok "$f"; else bad "missing $f - run: sudo $0 apply"; fi
  done
  newest="$(stat -c %Y "$RULE" "$UNIT" "$ZRAM" "$SYSCTL" 2>/dev/null | sort -n | tail -n1)"
  if [[ -n "$newest" ]]; then
    if (( newest > $(awk '/^btime/ {print $2}' /proc/stat) )); then
      bad "no reboot since apply - reboot, then verify again"
    else
      ok "rebooted since apply"
    fi
  fi

  echo "Suspend:"
  for d in ${WAKE_DEVS//|/ }; do
    expect "wakeup $d" "$(rd "/sys/bus/pci/devices/$d/power/wakeup")" disabled
  done
  fail="$(rd "$STATS/fail")"; succ="$(rd "$STATS/success")"
  if (( ${fail:-0} > 0 )); then
    bad "$fail of $((fail + succ)) suspends failed this boot"
  elif (( ${succ:-0} > 0 )); then
    ok "$succ suspends this boot, none failed"
  else
    info "no suspends yet this boot - test with: sudo $0 suspend-test"
  fi

  echo "Battery:"
  expect "battery-charge-limit.service" "$(systemctl is-active battery-charge-limit.service 2>/dev/null)" active
  expect "charge limit" "$(rd "$BAT")" "$LIMIT"

  echo "Memory:"
  mem="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  size="$(rd /sys/block/zram0/disksize)"
  if [[ "$size" =~ ^[0-9]+$ ]] && (( size > 0 && size <= mem * 1024 * 11 / 10 )); then
    ok "zram $((size >> 20))M, ram $((mem >> 10))M"
  else
    bad "zram ${size:-missing} bytes, want about ram ($((mem >> 10))M)"
  fi
  expect "zram algorithm" "$(sed -nE 's/.*\[([^]]+)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null)" zstd
  expect "vm.swappiness" "$(rd /proc/sys/vm/swappiness)" 180
  expect "vm.page-cluster" "$(rd /proc/sys/vm/page-cluster)" 0

  # set by the user through tuned-ppd, which restores it from this file
  echo "CPU:"
  v="$(rd /etc/tuned/ppd_base_profile)"
  if [[ -n "$v" && "$v" != power-saver ]]; then
    ok "power profile $v kept"
  else
    bad "power profile ${v:-unknown} - pick balanced in the plasma power applet"
  fi
  expect "intel_pstate/no_turbo" "$(rd /sys/devices/system/cpu/intel_pstate/no_turbo)" 0

  echo
  if (( fails > 0 )); then
    echo "$fails check(s) failed."
    exit 1
  fi
  echo "All fixes held."
}

# suspend $1 times with an rtc wake; the kernel fail counter is the verdict
suspend_test() {
  local n="$1" i before
  need_root suspend-test
  command -v rtcwake >/dev/null || { echo "rtcwake missing (util-linux)" >&2; exit 1; }

  echo "Suspend test: $n cycle(s), 15 s each:"
  for ((i = 1; i <= n; i++)); do
    before="$(rd "$STATS/fail")"
    rtcwake -m mem -s 15 >/dev/null 2>&1
    if (( $(rd "$STATS/fail") > before )); then
      bad "cycle $i: suspend failed (errno $(rd "$STATS/last_failed_errno"))"
    else
      ok "cycle $i: suspended and resumed"
    fi
    sleep 5  # let devices settle, as between real suspends
  done
  (( fails == 0 )) || exit 1
}

case "${1:-}" in
  apply) apply ;;
  verify) verify ;;
  suspend-test) suspend_test "${2:-3}" ;;
  *) echo "usage: $0 apply | verify | suspend-test [cycles]" >&2; exit 2 ;;
esac
