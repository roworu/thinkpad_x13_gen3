#!/usr/bin/env bash
# read-only check: reports whether this repo's tweaks are installed and
# active, plus host/bios items the repo cannot fix. exits non-zero if a
# repo component is missing or not fully applied. warnings do not affect
# the exit code.
set -uo pipefail

CONF_DIR="$HOME/.config/pipewire/pipewire.conf.d"
AUDIO_MODPROBE="/etc/modprobe.d/audio-powersave.conf"
WIFI_NM_CONF="/etc/NetworkManager/conf.d/wifi-powersave.conf"
AUDIO_POWER_SAVE="/sys/module/snd_hda_intel/parameters/power_save"
HDA_DRIVER_DIR="/sys/bus/pci/drivers/snd_hda_intel"
BAT="/sys/class/power_supply/BAT0"

problems=0
warnings=0
PENDING=""

# print the header queued by section() before the first line under it
flush() { [[ -z "$PENDING" ]] || { printf '\n%s:\n' "$PENDING"; PENDING=""; }; }
ok() { flush; printf '  [ ok ] %s\n' "$*"; }
miss() { flush; printf '  [miss] %s\n' "$*"; problems=$((problems + 1)); }
warn() { flush; printf '  [warn] %s\n' "$*"; warnings=$((warnings + 1)); }
info() { flush; printf '  [info] %s\n' "$*"; }

# queue a header that prints only if the next check reports something,
# so checks whose sources are missing stay silent. "" drops it.
section() { PENDING="$1"; }

# count fixed-string matches in $KLOG; grep prints 0 when nothing matched
klog_count() {
  grep -c -F -- "$1" <<<"$KLOG" || true
}

# count fixed-string matches in the journal; extra args go to journalctl.
# prints 0 when journalctl is missing.
journal_count() {
  local pattern="$1"; shift
  command -v journalctl >/dev/null 2>&1 || { echo 0; return; }
  timeout 10 journalctl "$@" --no-pager 2>/dev/null \
    | grep -c -F -- "$pattern" || true
}

# first match of an extended regex in $KLOG, empty when none
klog_match() {
  grep -m1 -oE -- "$1" <<<"$KLOG" || true
}

# print a sysfs file, or nothing when it is missing
rd() { cat "$1" 2>/dev/null; }

# print the driver bound to sysfs device $1, or nothing
drv() {
  local l
  l="$(readlink "$1/driver" 2>/dev/null)" && printf '%s\n' "${l##*/}"
}

# name of pci device dir $1 from pci.ids, or vendor:device
pci_name() {
  lspci -s "${1##*/}" 2>/dev/null | sed -E 's/^[^ ]+ [^:]+: //; s/ \(rev [0-9a-f]+\)$//' | grep . \
    || printf '%s:%s\n' "$(rd "$1/vendor")" "$(rd "$1/device")"
}

# short pipewire node name: alsa_..HiFi__Speaker__sink -> Speaker
node_short() {
  local n="${1%__*}"
  printf '%s\n' "${n##*__}"
}

# print the hwmon dir whose name is $1
hwmon_dir() {
  local h
  for h in /sys/class/hwmon/hwmon*; do
    [[ "$(rd "$h/name")" == "$1" ]] && { printf '%s\n' "$h"; return; }
  done
}

# ok when sysfs device $1 is bound to one of the |-separated drivers in $3,
# else warn. $2 labels the line, optional $4 is appended to the ok line.
want_drv() {
  local d
  d="$(drv "$1")"
  if [[ -n "$d" && "|$3|" == *"|$d|"* ]]; then
    ok "$2: $d${4:+, $4}"
  else
    warn "$2: driver ${d:-none}, expected ${3//|/ or }"
  fi
}

check_platform() {
  local dmi=/sys/class/dmi/id model ec level h t cpu nvme wifi fan

  [[ -r "$dmi/product_version" ]] || return 0
  model="$(rd "$dmi/product_version")"
  if [[ "$model" == "ThinkPad X13 Gen 3" ]]; then
    ok "$model ($(rd "$dmi/product_name"))"
  else
    warn "model '$model' - this repo targets the ThinkPad X13 Gen 3"
  fi
  ec="$(rd "$dmi/ec_firmware_release")"
  info "bios $(rd "$dmi/bios_version") $(rd "$dmi/bios_date")${ec:+, ec $ec}"

  if [[ -d /sys/devices/platform/thinkpad_acpi ]]; then
    ok "thinkpad_acpi loaded (hotkeys, leds, fan, charge limit, platform profile)"
    level="$(sed -n 's/^level:[[:space:]]*//p' /proc/acpi/ibm/fan 2>/dev/null)"
    if [[ -n "$level" && "$level" != "auto" ]]; then
      warn "fan level fixed at '$level' - firmware fan control is off"
    fi
  else
    warn "thinkpad_acpi not loaded - no hotkeys, fan control or charge limit"
  fi

  if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
    ok "tpm $(rd /sys/class/tpm/tpm0/tpm_version_major).0: $(drv /sys/class/tpm/tpm0/device)"
  fi
  if compgen -G "/sys/class/iommu/dmar*" >/dev/null; then
    ok "iommu (vt-d) on"
  else
    warn "iommu off - enable vt-d in bios, thunderbolt dma protection needs it"
  fi

  # millidegrees -> degrees, for whichever sensors exist
  h="$(hwmon_dir coretemp)"; t="$(rd "$h/temp1_input")"; cpu="${t:+cpu $((t / 1000))C}"
  h="$(hwmon_dir nvme)"; t="$(rd "$h/temp1_input")"; nvme="${t:+nvme $((t / 1000))C}"
  h="$(hwmon_dir iwlwifi_1)"; t="$(rd "$h/temp1_input")"; wifi="${t:+wifi $((t / 1000))C}"
  h="$(hwmon_dir thinkpad)"; t="$(rd "$h/fan1_input")"; fan="${t:+fan $t rpm${level:+ ($level)}}"
  [[ -n "$cpu$nvme$wifi$fan" ]] && info "sensors: $cpu $nvme $wifi $fan"
}

check_cpu() {
  local c=/sys/devices/system/cpu model pcores ecores st gov idle vul n

  [[ -r "$c/cpu0/cpufreq/scaling_driver" ]] || return 0
  model="$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo 2>/dev/null | head -n1)"
  pcores="$(rd /sys/devices/cpu_core/cpus)"
  ecores="$(rd /sys/devices/cpu_atom/cpus)"
  info "${model:-cpu}: threads $(rd "$c/online")${pcores:+ (p-core threads $pcores, e-cores $ecores)}, microcode $(rd "$c/cpu0/microcode/version")"

  st="$(rd "$c/intel_pstate/status")"
  gov="$(rd "$c/cpu0/cpufreq/scaling_governor")"
  if [[ "$(rd "$c/cpu0/cpufreq/scaling_driver")" == "intel_pstate" && "$st" == "active" ]]; then
    ok "cpufreq: intel_pstate active (hwp), governor $gov"
  else
    warn "cpufreq: $(rd "$c/cpu0/cpufreq/scaling_driver") ${st} - intel_pstate active is the right driver here"
  fi

  idle="$(rd "$c/cpuidle/current_driver")"
  if [[ "$idle" == "intel_idle" ]]; then
    ok "cpuidle: intel_idle, governor $(rd "$c/cpuidle/current_governor")"
  else
    warn "cpuidle: ${idle:-none}, expected intel_idle"
  fi

  vul="$(grep -l '^Vulnerable' "$c"/vulnerabilities/* 2>/dev/null | sed 's#.*/##' | paste -sd ' ' -)"
  if [[ -n "$vul" ]]; then
    warn "unmitigated cpu vulnerabilities: $vul"
  elif [[ -d "$c/vulnerabilities" ]]; then
    ok "cpu vulnerabilities mitigated or not affected"
  fi

  # counts power-limit throttling too, not only heat
  n="$(rd "$c/cpu0/thermal_throttle/package_throttle_count")"
  [[ "$n" =~ ^[1-9] ]] && info "package throttle events since boot: $n (power limit or heat)"
}

check_gpu() {
  local dev=/sys/bus/pci/devices/0000:00:02.0 card o guc huc dmc rp0 max panel mode scale bl ext=""

  [[ -d "$dev" ]] || return 0
  want_drv "$dev" "gpu $(pci_name "$dev")" "i915|xe"

  if [[ "$KLOG" == *"i915 0000:00:02.0"* ]]; then
    guc="$(klog_match 'GuC firmware [^ ]+ version [0-9.]+')"
    huc="$(klog_match 'HuC firmware [^ ]+ version [0-9.]+')"
    dmc="$(klog_match 'DMC firmware [^ ]+ \(v[0-9.]+')"
    if [[ -n "$guc" && "$KLOG" == *"HuC: authenticated"* && "$KLOG" == *"GUC: submission enabled"* ]]; then
      ok "gpu firmware: guc ${guc##* } (submission, slpc), huc ${huc##* } authenticated${dmc:+, dmc ${dmc##*(v}}"
    else
      warn "gpu firmware incomplete: guc '${guc##* }', huc '${huc##* }' - check linux-firmware"
    fi
  fi

  for card in "$dev"/drm/card*; do
    [[ -r "$card/gt_RP0_freq_mhz" ]] || continue
    rp0="$(rd "$card/gt_RP0_freq_mhz")"
    max="$(rd "$card/gt_max_freq_mhz")"
    if [[ "$max" == "$rp0" ]]; then
      ok "gpu clock $(rd "$card/gt_min_freq_mhz")-$max MHz (hardware max)"
    else
      warn "gpu max clock capped at $max of $rp0 MHz"
    fi

    for o in "$card"/card*-*; do
      [[ -r "$o/status" ]] || continue
      if [[ "$o" == *-eDP-* ]]; then
        panel="$(tr -c '[:print:]' '\n' < "$o/edid" 2>/dev/null | grep -E '^.{5,}$' | sed 's/ *$//' | paste -sd ' ' -)"
        if [[ "$(rd "$o/status")" == "connected" ]]; then
          ok "panel ${panel:-unknown}: native $(head -n1 "$o/modes" 2>/dev/null)"
        else
          warn "internal panel not connected"
        fi
      elif [[ "$(rd "$o/status")" == "connected" ]]; then
        ext+="${o##*/card?-} ($(head -n1 "$o/modes" 2>/dev/null)) "
      fi
    done
  done
  [[ -n "$ext" ]] && info "external displays: ${ext% }"

  if command -v kscreen-doctor >/dev/null 2>&1; then
    o="$(timeout 10 kscreen-doctor -o 2>/dev/null | sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g' \
      | awk '/^Output:/ {e = ($3 ~ /^eDP/)} e')"
    mode="$(grep -oE '[0-9]+x[0-9]+@[0-9.]+\*' <<<"$o" | tr -d '*')"
    scale="$(sed -n 's/^[[:space:]]*Scale: //p' <<<"$o")"
    [[ -n "$mode" ]] && info "desktop mode $mode Hz, scale ${scale:-1}"
  fi

  for bl in /sys/class/backlight/*; do
    rp0="$(rd "$bl/actual_brightness")"
    max="$(rd "$bl/max_brightness")"
    [[ "$rp0" =~ ^[0-9]+$ && "$max" =~ ^[1-9][0-9]*$ ]] || continue
    if [[ "${bl##*/}" == "intel_backlight" ]]; then
      ok "backlight: intel_backlight (native), $((rp0 * 100 / max))%"
    else
      info "backlight interface: ${bl##*/}"
    fi
  done
}

check_accel() {
  local va drvline c dec="" enc="" vk gl n

  [[ -e /sys/class/drm/renderD128 ]] || return 0
  if [[ -r /dev/dri/renderD128 && -w /dev/dri/renderD128 ]]; then
    ok "render node /dev/dri/renderD128 accessible"
  else
    warn "no access to /dev/dri/renderD128 - apps cannot use the gpu"
  fi

  # mesa tools would write a shader cache to $HOME without this
  export MESA_SHADER_CACHE_DISABLE=true

  if command -v vainfo >/dev/null 2>&1; then
    va="$(timeout 10 vainfo 2>/dev/null)"
    drvline="$(sed -n 's/^vainfo: Driver version: //p' <<<"$va")"
    for c in H264Main:h264 HEVCMain:hevc HEVCMain10:hevc10 VP9Profile0:vp9 VP9Profile2:vp9-10 AV1Profile0:av1; do
      grep -qE "VAProfile${c%%:*}[[:space:]]+:[[:space:]]+VAEntrypointVLD" <<<"$va" && dec+="${c##*:} "
      grep -qE "VAProfile${c%%:*}[[:space:]]+:[[:space:]]+VAEntrypointEnc" <<<"$va" && enc+="${c##*:} "
    done
    if [[ "$dec" == *av1* ]]; then
      ok "va-api ${drvline%% for *} $(grep -oE '[0-9.]+ \(' <<<"$drvline" | tr -d ' (') - decode: ${dec% }; encode: ${enc% }"
    elif [[ -n "$drvline" ]]; then
      warn "va-api '$drvline' lacks av1 decode - use intel-media-driver (iHD)"
    else
      warn "va-api does not initialize - install intel-media-driver"
    fi
  fi

  if command -v vulkaninfo >/dev/null 2>&1; then
    vk="$(timeout 20 vulkaninfo --summary 2>/dev/null | awk -F' *= *' '
      function out() { if (t ~ /INTEGRATED|DISCRETE/) print n " (" i ")"; n = i = t = "" }
      /^GPU[0-9]+:/ { out() }
      $1 ~ /deviceName$/ { n = $2 }
      $1 ~ /driverInfo$/ { i = $2 }
      $1 ~ /deviceType$/ { t = $2 }
      END { out() }' | head -n1)"
    if [[ -n "$vk" ]]; then
      ok "vulkan: $vk"
    else
      warn "vulkan: no hardware device, software only - install mesa-vulkan-drivers"
    fi
  fi

  if command -v eglinfo >/dev/null 2>&1; then
    gl="$(timeout 20 eglinfo -B 2>/dev/null | sed -n 's/^OpenGL core profile renderer: //p' | head -n1)"
    if [[ "$gl" == *llvmpipe* ]]; then
      warn "opengl renders in software (llvmpipe)"
    elif [[ -n "$gl" ]]; then
      ok "opengl: $gl"
    fi
  fi

  if command -v clinfo >/dev/null 2>&1; then
    n="$(timeout 10 clinfo 2>/dev/null | sed -n 's/^Number of platforms *//p' | head -n1)"
    if [[ "$n" =~ ^[1-9] ]]; then
      ok "opencl: $n platform(s)"
    elif [[ "$n" == "0" ]]; then
      info "opencl: no runtime - install intel-compute-runtime for gpu compute"
    fi
  fi
}

check_sound() {
  local dev=/sys/bus/pci/devices/0000:00:1f.3 fw f codec="" sub="" st sink

  [[ -d "$dev" ]] || return 0
  # sof is required here: snd_hda_intel cannot drive the dmic
  fw="$(klog_match 'Firmware info: version [0-9:.-]+')"
  want_drv "$dev" "audio $(pci_name "$dev")" "sof-audio-pci-intel-tgl" "${fw:+sof firmware ${fw##* }}"

  for f in /proc/asound/card*/codec#*; do
    grep -qs '^Codec: Realtek' "$f" || continue
    codec="$(sed -n 's/^Codec: //p' "$f")"
    sub="$(sed -n 's/^Subsystem Id: 0x//p' "$f")"
  done
  if [[ "$sub" == "17aa22ef" ]]; then
    ok "codec $codec, subsystem 17aa:22ef - matches the dolby profile"
  elif [[ -n "$codec" ]]; then
    warn "codec $codec, subsystem $sub - the dolby profile was made for 17aa:22ef"
  else
    warn "no realtek codec found - speakers and headset jack have no codec"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    st="$(systemctl --user is-active pipewire wireplumber pipewire-pulse 2>/dev/null | paste -sd ' ' -)"
    if [[ "$st" == "active active active" ]]; then
      ok "pipewire, wireplumber, pipewire-pulse active"
    elif [[ -n "$st" ]]; then
      warn "pipewire / wireplumber / pipewire-pulse: $st"
    fi
  fi

  if command -v pactl >/dev/null 2>&1; then
    sink="$(pactl get-default-sink 2>/dev/null)"
    [[ -n "$sink" ]] && info "default output: $(node_short "$sink")$([[ "$(pactl get-sink-mute @DEFAULT_SINK@ 2>/dev/null)" == *yes ]] && echo ", muted")"
  fi
}

check_microphone() {
  local src mute vol

  [[ -d /sys/bus/pci/devices/0000:00:1f.3 ]] || return 0
  if grep -qs 'DMIC' /proc/asound/pcm; then
    ok "internal digital mic: sof dmic pcm present"
  else
    warn "no dmic pcm - the internal mic needs the sof driver and topology"
  fi

  command -v pactl >/dev/null 2>&1 || return 0
  if pactl list short sources 2>/dev/null | grep -q 'HiFi__Mic1__source'; then
    ok "pipewire source HiFi__Mic1__source (digital mic, the mic filter target)"
  else
    warn "no HiFi__Mic1__source in pipewire - the mic filter has no input"
  fi
  src="$(pactl get-default-source 2>/dev/null)"
  [[ -n "$src" ]] || return 0
  mute="$(pactl get-source-mute @DEFAULT_SOURCE@ 2>/dev/null)"
  vol="$(pactl get-source-volume @DEFAULT_SOURCE@ 2>/dev/null | grep -oE '[0-9]+%' | head -n1)"
  info "default input: $(node_short "$src") at ${vol:-?}$([[ "$mute" == *yes ]] && echo ", muted")"
}

check_wifi() {
  local n="" i dev model op fw reg link freq sig rate band gen r

  for i in /sys/class/net/*; do
    [[ -d "$i/wireless" ]] && { n="$i"; break; }
  done
  [[ -n "$n" ]] || return 0
  dev="$n/device"
  model="$(klog_match 'Detected Intel\(R\) Wi-Fi [^,]+' | sed 's/^Detected //')"
  op=""
  [[ -d /sys/module/iwlmvm ]] && op="op mode iwlmvm"
  [[ -d /sys/module/iwlmld ]] && op="op mode iwlmld"
  want_drv "$dev" "wifi ${model:-$(rd "$dev/vendor"):$(rd "$dev/device")}" "iwlwifi" "$op"

  if command -v ethtool >/dev/null 2>&1; then
    fw="$(ethtool -i "${n##*/}" 2>/dev/null | sed -n 's/^firmware-version: //p')"
    [[ -n "$fw" ]] && ok "wifi firmware $fw"
  fi

  for r in /sys/class/rfkill/rfkill*; do
    [[ "$(rd "$r/type")" == "wlan" ]] || continue
    [[ "$(rd "$r/hard")" == "1" ]] && warn "wifi hard-blocked (bios or switch)"
    [[ "$(rd "$r/soft")" == "1" ]] && warn "wifi soft-blocked - run: rfkill unblock wifi"
  done

  command -v iw >/dev/null 2>&1 || return 0
  # an unset (00) domain limits channels and blocks 6 GHz
  reg="$(iw reg get 2>/dev/null | awk '/^global/ {g = 1} g && /^country/ {sub(":", "", $2); print $2; exit}')"
  if [[ "$reg" == "00" ]]; then
    warn "wifi regulatory domain unset (00) - 6 GHz and some 5 GHz channels blocked"
  elif [[ -n "$reg" ]]; then
    ok "wifi regulatory domain $reg"
  fi

  link="$(iw dev "${n##*/}" link 2>/dev/null)"
  if [[ "$link" == Connected* ]]; then
    freq="$(sed -n 's/^[[:space:]]*freq: \([0-9]*\).*/\1/p' <<<"$link")"
    sig="$(sed -n 's/^[[:space:]]*signal: \(-*[0-9]*\).*/\1/p' <<<"$link")"
    rate="$(sed -n 's/^[[:space:]]*rx bitrate: \([0-9.]* MBit\/s\).*/\1/p' <<<"$link")"
    band="2.4 GHz"; (( ${freq:-0} > 5900 )) && band="6 GHz"
    (( ${freq:-0} > 4900 && ${freq:-0} <= 5900 )) && band="5 GHz"
    case "$link" in
      *EHT-*) gen="wifi 7" ;; *HE-*) gen="wifi 6" ;; *VHT-*) gen="wifi 5" ;; *) gen="wifi 4 or older" ;;
    esac
    if (( ${sig:-0} < -75 )); then
      warn "wifi signal weak: $sig dBm on $band"
    else
      ok "wifi link: $band, $gen, $sig dBm, rx $rate"
    fi
  elif [[ -n "$link" ]]; then
    info "wifi not connected"
  fi
}

check_bluetooth() {
  local h=/sys/class/bluetooth/hci0 usb ver file r st show conn

  [[ -d "$h" ]] || return 0
  usb="$(readlink -f "$h/device/..")"
  want_drv "$h/device" "bluetooth $(rd "$usb/idVendor"):$(rd "$usb/idProduct")" "btusb" \
    "usb autosuspend $(rd /sys/module/btusb/parameters/enable_autosuspend)"

  ver="$(klog_match 'hci0: Firmware Version: [0-9.-]+')"
  file="$(klog_match 'hci0: Found device firmware: [^ ]+')"
  [[ -n "$ver" ]] && ok "bluetooth firmware ${ver##* }${file:+ (${file##* })}"

  for r in /sys/class/rfkill/rfkill*; do
    [[ "$(rd "$r/type")" == "bluetooth" ]] || continue
    [[ "$(rd "$r/hard")" == "1" ]] && warn "bluetooth hard-blocked ($(rd "$r/name"))"
    [[ "$(rd "$r/soft")" == "1" ]] && warn "bluetooth soft-blocked ($(rd "$r/name")) - run: rfkill unblock bluetooth"
  done

  if command -v systemctl >/dev/null 2>&1; then
    st="$(systemctl is-active bluetooth 2>/dev/null)"
    [[ -n "$st" && "$st" != "active" ]] && warn "bluetooth.service $st"
  fi

  command -v bluetoothctl >/dev/null 2>&1 || return 0
  show="$(timeout 5 bluetoothctl show 2>/dev/null)"
  if [[ "$show" == *"Powered: yes"* ]]; then
    conn="$(timeout 5 bluetoothctl devices Connected 2>/dev/null | cut -d' ' -f3- | paste -sd ',' -)"
    ok "bluetooth adapter powered, connected: ${conn:-none}"
  elif [[ -n "$show" ]]; then
    info "bluetooth adapter powered off"
  fi
}

check_input() {
  local i name d kbd="" tp="" hk="" l b ok_leds=1

  compgen -G "/sys/class/input/input*" >/dev/null || return 0
  for i in /sys/class/input/input*; do
    name="$(rd "$i/name")"
    d="$(drv "$i/device")"
    case "$name" in
      "AT Translated Set 2 keyboard") kbd="$d" ;;
      *TrackPoint*) tp="$d" ;;
      "ThinkPad Extra Buttons") hk="$d" ;;
    esac
  done
  if [[ "$kbd" == "atkbd" ]]; then ok "keyboard: atkbd (i8042)"; else warn "keyboard: driver ${kbd:-none}, expected atkbd"; fi
  if [[ "$tp" == "psmouse" ]]; then ok "trackpoint: psmouse"; else warn "trackpoint: driver ${tp:-none}, expected psmouse"; fi
  if [[ "$hk" == "thinkpad_acpi" ]]; then ok "fn hotkeys: thinkpad_acpi"; else warn "fn hotkeys: no ThinkPad Extra Buttons device"; fi

  l=/sys/class/leds/tpacpi::kbd_backlight
  if [[ -r "$l/max_brightness" ]]; then
    ok "keyboard backlight: level $(rd "$l/brightness") of $(rd "$l/max_brightness") (fn+space)"
  else
    warn "no keyboard backlight led"
  fi

  # the mute keys' leds follow alsa through these triggers
  for b in mute:audio-mute micmute:audio-micmute; do
    grep -qs "\[${b#*:}\]" "/sys/class/leds/platform::${b%%:*}/trigger" || ok_leds=0
  done
  if (( ok_leds )); then
    ok "mute and mic-mute leds follow audio"
  else
    warn "mute / mic-mute leds not linked to audio (leds-trigger-audio)"
  fi
}

check_usb() {
  local d i c x id name drvs miss port parts="" t st

  compgen -G "/sys/bus/usb/devices/usb*" >/dev/null || return 0
  for d in /sys/bus/usb/devices/*; do
    [[ -r "$d/idVendor" && "${d##*/}" != usb* ]] || continue
    id="$(rd "$d/idVendor"):$(rd "$d/idProduct")"
    name="$(rd "$d/product")"
    [[ -n "$name" ]] || name="$(lsusb -d "$id" 2>/dev/null | head -n1 | sed 's/.*ID [0-9a-f:]* //')"
    drvs=""; miss=""
    for i in "$d/${d##*/}":*; do
      [[ -d "$i" ]] || continue
      c="$(rd "$i/bInterfaceClass")"
      x="$(drv "$i")"
      # 0b: ccid smart card, driven from user space by pcscd
      [[ -z "$x" && "$c" == "0b" ]] && x="pcscd (user space)"
      # ff from goodix (27c6): fingerprint reader, driven from user space by libfprint
      [[ -z "$x" && "$c" == "ff" && "$id" == 27c6:* ]] && x="libfprint (user space)"
      if [[ -n "$x" ]]; then
        [[ " $drvs " == *" $x "* ]] || drvs+="$x "
      elif [[ "$c" != "fe" ]]; then
        # fe is a firmware-update interface, unused in normal operation
        miss+="${i##*/} "
      fi
    done
    if [[ -n "$miss" ]]; then
      warn "usb $id ${name:-device}: no driver on ${miss% }"
    else
      ok "usb $id ${name:-device} ($(rd "$d/speed")M, pm $(rd "$d/power/control")): ${drvs% }"
    fi
    # pcscd is socket-activated: the socket or the daemon is enough
    if [[ "$drvs" == *pcscd* ]] && command -v systemctl >/dev/null 2>&1; then
      st="$(systemctl is-active pcscd.socket pcscd 2>/dev/null | paste -sd ' ' -)"
      [[ -n "$st" && " $st " != *" active "* ]] \
        && warn "smartcard reader present but pcscd.socket and pcscd are not active"
    fi
    if [[ "$drvs" == *libfprint* ]] && ! command -v fprintd-list >/dev/null 2>&1; then
      warn "fingerprint reader present but fprintd is not installed"
    fi
  done

  for port in /sys/class/typec/port[0-9]; do
    [[ -d "$port" ]] || continue
    t="${port##*/}"
    if [[ -d "$port-partner" ]]; then
      parts+="$t: $(grep -oE '\[[a-z]+\]' "$port/power_role" | tr -d '[]') $(rd "$port/power_operation_mode"); "
    else
      parts+="$t: empty; "
    fi
  done
  [[ -n "$parts" ]] && ok "usb-c ($(drv /sys/bus/platform/devices/USBC000:00)): ${parts%; }"

  t=/sys/bus/thunderbolt/devices/domain0
  if [[ -r "$t/security" ]]; then
    if [[ "$(rd "$t/iommu_dma_protection")" == "1" ]]; then
      ok "thunderbolt 4: dma protection on, security $(rd "$t/security") (authorize with boltctl)"
    else
      warn "thunderbolt dma protection off - enable vt-d / kernel dma protection in bios"
    fi
  fi
}

check_drivers() {
  local d c id n=0 fw probe
  local -a nodrv=()

  [[ -d /sys/bus/pci/devices ]] || return 0
  for d in /sys/bus/pci/devices/*; do
    [[ -r "$d/class" ]] || continue
    n=$((n + 1))
    [[ -n "$(drv "$d")" ]] && continue
    c="$(rd "$d/class")"
    id="$(rd "$d/vendor"):$(rd "$d/device")"
    # driverless by design: isa/lpc bridge, pch shared sram, gna (no upstream driver)
    case "$c:$id" in
      0x0601*|0x0500*|*:0x8086:0x464f) continue ;;
    esac
    nodrv+=("${d##*/} $(pci_name "$d")")
  done
  if [[ "${#nodrv[@]}" -gt 0 ]]; then
    warn "pci devices with no driver: ${nodrv[*]}"
  else
    ok "all $n pci devices have a driver (lpc bridge, sram and gna need none)"
  fi

  [[ -n "$KLOG" ]] || return 0
  fw="$(grep -oE 'Direct firmware load for [^ ]+ failed|firmware: failed to load [^ ]+' <<<"$KLOG" \
    | grep -oE '[^ ]+\.(bin|ucode|sfi|ddc|pnvm|ri|zst|xz)|for [^ ]+' | sort -u | paste -sd ' ' -)"
  probe="$(grep -cE 'probe (with driver [^ ]+ )?failed with error|probe of [^ ]+ failed with error' <<<"$KLOG")"
  [[ -n "$fw" ]] && warn "missing firmware this boot: $fw"
  [[ "$probe" -gt 0 ]] && warn "$probe driver probe failure(s) this boot - see: journalctl -k -b | grep 'failed with error'"
  [[ -z "$fw" && "$probe" -eq 0 ]] && ok "no missing firmware or failed driver probes this boot"
}

check_speakers() {
  local conf variant irs path node

  printf '\nSpeaker filter (Dolby):\n'

  conf="$(compgen -G "$CONF_DIR/Dolby_*.conf" | head -n1)"
  if [[ -z "$conf" ]]; then
    miss "not installed (no Dolby_*.conf in $CONF_DIR)"
    return
  fi
  variant="$(basename "$conf" .conf)"
  ok "installed: $variant"

  irs="$CONF_DIR/$variant.irs"
  if [[ -f "$irs" ]]; then
    ok "impulse response: $variant.irs"
  else
    miss "missing impulse response: $variant.irs"
  fi

  path="$(sed -nE 's/.*filename = "([^"]+)".*/\1/p' "$conf" | head -n1)"
  if [[ -n "$path" && -f "$path" ]]; then
    ok "convolver path resolves"
  else
    miss "convolver path does not resolve: ${path:-none}"
  fi

  node="${variant//_/-}"
  if command -v pw-cli >/dev/null 2>&1; then
    if pw-cli ls Node 2>/dev/null | grep -qF "$node"; then
      ok "filter node loaded"
    else
      miss "filter node not loaded (restart pipewire?)"
    fi
  fi

  if pgrep -x easyeffects >/dev/null 2>&1; then
    warn "EasyEffects is running - it will double-process the audio"
  fi
}

check_mic() {
  local conf plugin default

  printf '\nMic noise suppression (RNNoise):\n'

  conf="$CONF_DIR/99-input-denoising.conf"
  if [[ ! -f "$conf" ]]; then
    miss "not installed (missing $conf)"
    return
  fi
  ok "conf installed"

  plugin="$(sed -nE 's/^[[:space:]]*plugin = (.*)$/\1/p' "$conf" | head -n1)"
  if [[ -n "$plugin" && -f "$plugin" ]]; then
    ok "plugin present: $plugin"
  else
    miss "plugin missing: ${plugin:-none}"
  fi

  if command -v pactl >/dev/null 2>&1; then
    default="$(pactl get-default-source 2>/dev/null || true)"
    if [[ "$default" == "rnnoise_source" ]]; then
      ok "default source: rnnoise_source"
    else
      miss "default source is '${default:-unknown}', expected rnnoise_source"
    fi
  fi
}

check_power() {
  local value state iface

  printf '\nPower tweaks:\n'

  if [[ -f "$AUDIO_MODPROBE" ]]; then
    ok "audio power-save conf installed"
  else
    miss "missing $AUDIO_MODPROBE"
  fi

  if [[ -f "$WIFI_NM_CONF" ]]; then
    ok "wifi power-save conf installed"
  else
    miss "missing $WIFI_NM_CONF"
  fi

  # snd_hda_intel only governs the codec when it owns the audio device; a
  # sof-bound device ignores the knob, so report the conf as inert there.
  # no driver dir means the module is not loaded: the param file decides.
  if [[ ! -d "$HDA_DRIVER_DIR" ]] || compgen -G "$HDA_DRIVER_DIR/0000:*" >/dev/null; then
    if [[ -r "$AUDIO_POWER_SAVE" ]]; then
      value="$(cat "$AUDIO_POWER_SAVE")"
      if [[ "$value" == "1" ]]; then
        ok "audio codec power_save active"
      else
        miss "audio codec power_save=$value (expected 1 - reboot or re-run)"
      fi
    else
      warn "cannot read $AUDIO_POWER_SAVE (snd_hda_intel not loaded?)"
    fi
  elif compgen -G "/sys/bus/pci/drivers/sof-*/0000:*" >/dev/null; then
    warn "audio power-save conf is inert here: the sof driver owns the audio device"
  else
    warn "snd_hda_intel is bound to no audio device - the conf has no effect"
  fi

  if command -v iw >/dev/null 2>&1; then
    iface="$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')"
    if [[ -n "$iface" ]]; then
      state="$(iw dev "$iface" get power_save 2>/dev/null | awk -F': ' '/[Pp]ower save/{print $2}')"
      if [[ "$state" == "on" ]]; then
        ok "wifi power_save on ($iface)"
      else
        miss "wifi power_save ${state:-unknown} ($iface)"
      fi
    fi
  fi
}

check_suspend_cpu() {
  local modes tuned="" epp profile n fail succ f v max=0 ac=0 p w c
  local -a srcs=() wakes=()
  local d dev

  printf '\nSuspend and cpu:\n'

  if [[ -r /sys/power/mem_sleep ]]; then
    modes="$(cat /sys/power/mem_sleep)"
    if [[ "$modes" == *deep* ]]; then
      ok "deep sleep available"
    else
      warn "s2idle only ($modes) - for S3 set bios: Config > Power > Power Settings > Sleep State"
    fi
  fi

  # only these fired the early wakes; usb, nvme and tb ports keep wakeup
  if [[ -d /sys/bus/pci/devices ]]; then
    for d in /sys/bus/pci/devices/*/; do
      [[ -r "$d/power/wakeup" ]] || continue
      [[ "$(cat "$d/power/wakeup" 2>/dev/null)" == "enabled" ]] || continue
      dev="$(basename "$d")"
      case "$dev" in
        0000:00:0d.0) srcs+=("$dev thunderbolt-usb") ;;
        0000:00:0d.2|0000:00:0d.3) srcs+=("$dev thunderbolt-nhi") ;;
      esac
    done
    if [[ "${#srcs[@]}" -gt 0 ]]; then
      warn "wakeup enabled on ${srcs[*]} - likely source of early-wake suspend failures, run: sudo power/reboot-fixes.sh apply"
    else
      ok "thunderbolt wakeup sources disabled"
    fi
  fi

  # wakeups that really fired this boot. /sys/class/wakeup is world
  # readable, unlike debugfs wakeup_sources
  for w in /sys/class/wakeup/wakeup*; do
    [[ -r "$w/name" && -r "$w/wakeup_count" ]] || continue
    dev="$(cat "$w/name")"
    [[ "$dev" == 0000:* ]] || continue
    c="$(cat "$w/wakeup_count")"
    [[ "$c" =~ ^[1-9][0-9]*$ ]] && wakes+=("$dev=$c")
  done
  [[ "${#wakes[@]}" -gt 0 ]] && info "pci wake events this boot: ${wakes[*]}"

  if [[ -r /sys/power/suspend_stats/fail ]]; then
    fail="$(cat /sys/power/suspend_stats/fail)"
    succ="$(cat /sys/power/suspend_stats/success 2>/dev/null)"
    if [[ "$fail" =~ ^[0-9]+$ && "$succ" =~ ^[0-9]+$ ]]; then
      if (( fail > 0 )); then
        warn "$fail of $((fail + succ)) suspend attempt(s) failed this boot"
      else
        ok "no failed suspends this boot ($succ ok)"
      fi
    fi
  fi

  n="$(journal_count "Some devices failed to suspend" -k --since "7 days ago")"
  [[ "$n" -gt 0 ]] && warn "$n failed suspend attempt(s) in the last 7 days"

  if [[ -r /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
    if [[ "$(cat /sys/devices/system/cpu/intel_pstate/no_turbo)" == "1" ]]; then
      warn "turbo boost off (intel_pstate/no_turbo=1) - cpu limited to base clock, check the power profile"
    else
      ok "turbo boost enabled"
    fi
  fi

  epp=""
  [[ -r /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference ]] \
    && epp="$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference)"
  profile=""
  [[ -r /sys/firmware/acpi/platform_profile ]] \
    && profile="$(cat /sys/firmware/acpi/platform_profile)"
  for f in /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
    [[ -r "$f" ]] || continue
    v="$(cat "$f")"
    [[ "$v" =~ ^[0-9]+$ ]] && (( v > max )) && max="$v"
  done
  if [[ -n "$epp" || -n "$profile" ]]; then
    info "cpu epp=${epp:-unknown} platform_profile=${profile:-unknown} max=$((max / 1000)) MHz (fn+l/m/h switches it)"
  fi

  if command -v tuned-adm >/dev/null 2>&1; then
    tuned="$(timeout 10 tuned-adm active 2>/dev/null | sed -n 's/^Current active profile: //p')"
    [[ -n "$tuned" ]] && info "tuned profile: $tuned"
  fi

  for p in /sys/class/power_supply/*; do
    [[ "$(cat "$p/type" 2>/dev/null)" == "Mains" && "$(cat "$p/online" 2>/dev/null)" == "1" ]] && ac=1
  done
  # low-power makes the EC lower the guaranteed ratio: ~800 MHz here
  if (( ac )) && [[ "$profile" == "low-power" || "$tuned" == "powersave" ]]; then
    warn "power-saver profile on ac power - pick balanced in the plasma power applet, or run: sudo tuned-adm profile balanced"
  fi
}

check_bios() {
  local out line bad=0

  command -v fwupdmgr >/dev/null 2>&1 || return 0

  out="$(timeout 20 fwupdmgr security 2>/dev/null | sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g')" || true
  [[ -n "$out" ]] || return 0

  printf '\nBios settings (fwupdmgr security):\n'
  while IFS= read -r line; do
    case "$line" in
      *"✘"*)
        warn "$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$line")"
        bad=1
        ;;
    esac
  done <<<"$out"
  [[ "$bad" -eq 1 ]] || ok "no failing hsi attributes"

  # reads cached metadata, so run fwupdmgr refresh first for a current answer
  out="$(timeout 20 fwupdmgr get-updates 2>/dev/null | sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g')" || true
  if grep -q "Upgrade available" <<<"$out"; then
    warn "firmware updates pending - run: fwupdmgr update"
  elif [[ -n "$out" ]]; then
    ok "no firmware updates pending (cached metadata)"
  fi
}

check_kernel_log() {
  local n

  [[ -n "$KLOG" ]] || return 0

  printf '\nKernel log (this boot):\n'

  n="$(klog_count "Microcode SW error")"
  [[ "$n" -gt 0 ]] && warn "iwlwifi: $n microcode sw error(s) - known open ucode/kernel regression"

  n="$(klog_count "failed to power down DSP")"
  [[ "$n" -gt 0 ]] && warn "sof: $n dsp power-down failure(s) during suspend"

  n="$(klog_count "missed_beacons")"
  [[ "$n" -gt 0 ]] && info "iwlwifi: $n missed-beacon report(s)"
}

check_battery() {
  local end full design caps max c v a

  [[ -d "$BAT" ]] || return 0

  printf '\nBattery:\n'

  if [[ -r "$BAT/charge_control_end_threshold" ]]; then
    end="$(cat "$BAT/charge_control_end_threshold")"
    if [[ "$end" =~ ^[0-9]+$ ]] && (( end < 100 )); then
      ok "charge limit ${end}%"
    else
      warn "charge limit ${end:-unknown}% - 80 slows battery aging"
    fi
  fi

  if [[ -r "$BAT/energy_full" && -r "$BAT/energy_full_design" ]]; then
    full="$(cat "$BAT/energy_full")"
    design="$(cat "$BAT/energy_full_design")"
    if [[ "$full" =~ ^[0-9]+$ && "$design" =~ ^[0-9]+$ ]] && (( design > 0 )); then
      info "battery health: $((full * 100 / design))% of design ($full/$design)"
    fi
  fi
  info "battery $(rd "$BAT/status"), $(rd "$BAT/capacity")%, $(rd "$BAT/cycle_count") cycles, $(rd "$BAT/manufacturer") $(rd "$BAT/model_name")"

  # usb-c charger: the partner lists the power it can supply (mV x mA)
  for caps in /sys/class/typec/port*-partner/usb_power_delivery/source-capabilities; do
    [[ -d "$caps" ]] || continue
    max=0
    for c in "$caps"/*; do
      v="$(rd "$c/voltage")"; a="$(rd "$c/maximum_current")"
      v="${v//[!0-9]/}"; a="${a//[!0-9]/}"
      [[ -n "$v" && -n "$a" ]] && (( v * a / 1000000 > max )) && max=$((v * a / 1000000))
    done
    if (( max >= 65 )); then
      ok "charger: usb-c pd up to $max W"
    elif (( max >= 45 )); then
      info "charger: usb-c pd up to $max W - lenovo ships 65 W here, this one charges slower under load"
    elif (( max > 0 )); then
      warn "charger supplies only $max W - the battery drains under load"
    fi
  done
}

check_touchpad() {
  local d name ctl pm header=1 jumps img off ids hid h

  for d in /sys/bus/i2c/devices/*/; do
    [[ -r "$d/name" && -r "$d/power/control" ]] || continue
    name="$(cat "$d/name" 2>/dev/null)"
    [[ "$name" == ELAN* || "$name" == *ouchpad* ]] || continue
    [[ "$header" -eq 1 ]] && { printf '\nTouchpad:\n'; header=0; }
    # hid-multitouch gives gestures and palm rejection; hid-generic
    # would leave a plain mouse
    if [[ -n "$(drv "$d")" ]]; then
      hid="$(for h in "$d"/0018:*; do drv "$h"; done | head -n1)"
      if [[ "$(drv "$d")" == "i2c_hid_acpi" && "$hid" == "hid-multitouch" ]]; then
        ok "touchpad $name: i2c_hid_acpi + hid-multitouch"
      else
        warn "touchpad $name: $(drv "$d") + ${hid:-no hid driver}, expected i2c_hid_acpi + hid-multitouch"
      fi
    fi
    ctl="$(cat "$d/power/control" 2>/dev/null)"
    pm="$(cat "$d/power/runtime_status" 2>/dev/null)"
    if [[ "$ctl" == "auto" && "$pm" == "unsupported" ]]; then
      # runtime pm is off for the device, so auto/on makes no difference
      info "touchpad $name runtime pm disabled - power/control=$ctl is inert"
    elif [[ "$ctl" == "auto" ]]; then
      warn "touchpad $name runtime pm auto - known elan i2c-hid issue, see power/README.md"
    else
      ok "touchpad $name runtime pm ${ctl:-unknown}"
    fi
  done

  [[ "$header" -eq 0 ]] || return 0

  # libinput logs through the compositor, not the kernel log, and rate limits
  # the message to 5 per 24h, so the count is a floor
  jumps="$(journal_count "Touch jump detected" -b)"
  [[ "$jumps" -gt 0 ]] \
    && warn "touchpad: $jumps touch-jump event(s) this boot - known elan fault, fix is upstream, see power/README.md"

  # the real fix is ELAN0676 in the kernel's 100 kHz i2c table. fedora
  # vmlinuz is zstd: skip the raw header up to the zstd magic. ELAN0678 is
  # in the same table, so its absence means the scan failed - stay silent.
  img="/boot/vmlinuz-$(uname -r)"
  if [[ -r "$img" ]] && command -v zstd >/dev/null 2>&1; then
    off="$(LC_ALL=C grep -abo -U -m1 $'\x28\xb5\x2f\xfd' "$img" 2>/dev/null | cut -d: -f1)"
    if [[ -n "$off" ]]; then
      ids="$(tail -c +$((off + 1)) "$img" | timeout 20 zstd -dc 2>/dev/null \
        | strings | grep -xE 'ELAN067[68]' | sort -u | tr '\n' ' ')"
      if [[ "$ids" == *ELAN0676* ]]; then
        ok "kernel carries the ELAN0676 100 kHz i2c quirk"
      elif [[ "$ids" == *ELAN0678* ]]; then
        info "kernel $(uname -r) lacks the ELAN0676 100 kHz i2c quirk"
      fi
    fi
  fi
}

# firefox hardware accel: flatpak firefox decodes through its sandbox
# va-api extension, rpm firefox through a host va driver. all of it is
# host-side setup, not a repo component, so a gap is a warn, never a miss.
#
# flatpak state is read off disk: any flatpak command would create cache
# and repo dirs under $HOME, and status.sh must not write anything.
check_browser() {
  local ff="" ver="" root="" rt="" driver="" dis=0 profiles=0 procs=0 va=0
  local meta pf prof name value p exe

  for meta in "$HOME/.local/share/flatpak/app/org.mozilla.firefox/x86_64"/*/active/metadata \
              /var/lib/flatpak/app/org.mozilla.firefox/x86_64/*/active/metadata; do
    [[ -f "$meta" ]] || continue
    root="${meta%/app/org.mozilla.firefox/*}"
    ver="$(tr '\0' '\n' < "${meta%/metadata}/deploy" | grep -A1 -x appdata-version | tail -n1)"
    rt="$(sed -n 's#^runtime=.*/##p' "$meta" | head -n1)"
    ff="flatpak"
    break
  done
  if [[ -z "$ff" ]] && command -v firefox >/dev/null 2>&1; then
    ver="$(timeout 10 firefox --version 2>/dev/null | awk 'NR == 1 {print $NF}')"
    [[ -n "$ver" ]] && ff="rpm"
  fi
  [[ -n "$ff" ]] || return 0

  printf '\nBrowser (firefox hardware accel):\n'
  ok "firefox ${ver:-unknown} ($ff)"

  if [[ "$ff" == "flatpak" ]]; then
    if [[ -n "$rt" && -d "$root/runtime/org.freedesktop.Platform.VAAPI.Intel/x86_64/$rt/active" ]]; then
      ok "va-api extension: org.freedesktop.Platform.VAAPI.Intel $rt"
    else
      warn "va-api extension missing for runtime '${rt:-unknown}' - video decodes on the cpu"
    fi
  elif [[ -f /usr/lib64/dri/iHD_drv_video.so || -f /usr/lib64/dri/i965_drv_video.so \
    || -f /usr/lib/dri/iHD_drv_video.so || -f /usr/lib/dri/i965_drv_video.so ]]; then
    ok "host va driver present"
  else
    warn "no intel va driver under /usr/lib{,64}/dri - install intel-media-driver"
  fi

  # report only prefs that turn acceleration off: the defaults differ
  # between firefox versions, so silence means "left at the default"
  for pf in "$HOME"/.var/app/org.mozilla.firefox/.mozilla/firefox/*/prefs.js \
            "$HOME"/.var/app/org.mozilla.firefox/config/mozilla/firefox/*/prefs.js \
            "$HOME"/.mozilla/firefox/*/prefs.js; do
    [[ -f "$pf" ]] || continue
    profiles=$((profiles + 1))
    prof="$(basename "$(dirname "$pf")")"
    while read -r name value; do
      case "$name:$value" in
        gfx.webrender.software:true|media.ffmpeg.vaapi.enabled:false|media.hardware-video-decoding.enabled:false)
          warn "pref disables acceleration in $prof: $name=$value"
          dis=$((dis + 1))
          ;;
      esac
    done < <(sed -nE 's/^user_pref\("([^"]+)", *(true|false)\);.*/\1 \2/p' "$pf" \
      | grep -E '^(gfx\.webrender\.software|media\.ffmpeg\.vaapi\.enabled|media\.hardware-video-decoding\.enabled) ')
  done
  if [[ "$profiles" -gt 0 && "$dis" -eq 0 ]]; then
    ok "profile prefs keep acceleration enabled"
  fi

  for p in $(pgrep -f firefox 2>/dev/null); do
    exe="$(readlink "/proc/$p/exe" 2>/dev/null)"
    case "$exe" in
      */firefox|*/firefox-bin) ;;
      *) continue ;;
    esac
    procs=$((procs + 1))
    grep -qE 'libva\.so|_drv_video\.so' "/proc/$p/maps" 2>/dev/null && va=1
  done
  if [[ "$procs" -eq 0 ]]; then
    info "firefox is not running - restart it to confirm va-api at runtime"
  elif [[ "$va" -eq 1 ]]; then
    ok "va driver loaded in a running firefox process"
  else
    warn "firefox runs without the va driver loaded - video decodes on the cpu"
  fi

  if command -v vainfo >/dev/null 2>&1; then
    driver="$(timeout 10 vainfo 2>/dev/null \
      | sed -n 's/^ *vainfo: Driver version: *//p' | head -n1)"
    if [[ -n "$driver" ]]; then
      ok "va-api driver: $driver"
    else
      warn "vainfo failed - the va-api driver does not initialize"
    fi
  else
    warn "libva-utils not installed - va-api cannot be verified (install libva-utils)"
  fi
}


check_memory() {
  local size mem algo sw pc

  [[ -d /sys/devices/system/memory && -r /proc/meminfo ]] || return 0
  mem="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  [[ "$mem" =~ ^[0-9]+$ ]] || return 0
  info "ram $((mem / 1048576)).$((mem % 1048576 * 10 / 1048576)) GiB usable"
  mem=$((mem * 1024))

  [[ -r /sys/block/zram0/disksize ]] || return 0
  size="$(cat /sys/block/zram0/disksize)"
  [[ "$size" =~ ^[1-9][0-9]*$ ]] || return 0
  algo="$(sed -nE 's/.*\[([^]]+)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null)"

  # zram keeps compressed pages in ram: sized far past ram it thrashes
  # before oomd (90% swap used) can ever act
  if (( size > mem * 3 / 2 )); then
    warn "zram $((size >> 30))G ${algo} is bigger than ram $((mem >> 30))G - set zram-size = ram in /etc/systemd/zram-generator.conf"
  else
    ok "zram $((size >> 30))G ${algo}"
  fi

  # swap tuning only matters when zram is the only swap
  awk 'NR > 1 && $1 !~ /zram/ {exit 1}' /proc/swaps 2>/dev/null || return 0
  sw="$(cat /proc/sys/vm/swappiness 2>/dev/null)"
  pc="$(cat /proc/sys/vm/page-cluster 2>/dev/null)"
  [[ "$sw" =~ ^[0-9]+$ && "$pc" =~ ^[0-9]+$ ]] || return 0
  if (( sw >= 100 && pc == 0 )); then
    ok "zram swap tuning: swappiness=$sw page-cluster=$pc"
  else
    warn "swappiness=$sw page-cluster=$pc are disk-swap values - for zram use 180 and 0"
  fi
}

check_storage() {
  local f last="" n cur top

  for n in /sys/class/nvme/nvme*; do
    [[ -r "$n/model" ]] || continue
    want_drv "$n/device" "nvme $(rd "$n/model" | sed 's/ *$//'), firmware $(rd "$n/firmware_rev" | sed 's/ *$//')" "nvme"
    cur="$(rd "$n/device/current_link_speed") x$(rd "$n/device/current_link_width")"
    top="$(rd "$n/device/max_link_speed") x$(rd "$n/device/max_link_width")"
    if [[ "$cur" == "$top" ]]; then
      ok "nvme link $cur (full speed)"
    else
      warn "nvme link $cur, max $top - degraded"
    fi
  done

  [[ -d /sys/fs/btrfs && "$(findmnt -no FSTYPE / 2>/dev/null)" == "btrfs" ]] || return 0

  # btrfs scrub writes its status here; no file means it never ran
  for f in /var/lib/btrfs/scrub.status.*; do
    [[ -e "$f" ]] && last="$(date -r "$f" +%F)"
  done
  if [[ -n "$last" ]]; then
    ok "btrfs last scrubbed $last"
  else
    warn "btrfs root never scrubbed - run: sudo btrfs scrub start /"
  fi

  if command -v snapper >/dev/null 2>&1 || command -v btrbk >/dev/null 2>&1; then
    ok "btrfs snapshot tool installed"
  else
    warn "no snapshots of the btrfs root - install snapper or btrbk"
  fi
}

check_services() {
  local u sys usr n w0

  command -v systemctl >/dev/null 2>&1 || return 0

  sys="$(systemctl --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | paste -sd ' ' -)"
  usr="$(systemctl --user --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | paste -sd ' ' -)"
  [[ -n "$sys" ]] && warn "failed system units: $sys"
  [[ -n "$usr" ]] && warn "failed user units: $usr"
  [[ -z "$sys$usr" ]] && ok "no failed units"

  w0="$warnings"
  for u in smb stratisd ModemManager rsyslog; do
    [[ "$(systemctl is-active "$u" 2>/dev/null)" == "active" ]] || continue
    case "$u" in
      smb) warn "smb running - samba listens on 139/445 on every network" ;;
      stratisd) [[ -d /dev/stratis ]] || warn "stratisd running with no stratis pools" ;;
      ModemManager) compgen -G "/sys/class/wwan/*" >/dev/null \
        || warn "ModemManager running with no wwan modem" ;;
      rsyslog) warn "rsyslog running - it copies the journal to /var/log/messages" ;;
    esac
  done
  [[ "$warnings" -eq "$w0" ]] && ok "no idle daemons (smb, stratisd, ModemManager, rsyslog)"

  if [[ "$(systemctl is-enabled libvirtd.service 2>/dev/null)" == "enabled" \
    && "$(systemctl is-enabled virtqemud.service 2>/dev/null)" == "enabled" ]]; then
    warn "libvirtd and the split virtqemud are both enabled - disable libvirtd.service and its sockets"
  fi

  if [[ -e /sys/devices/platform/thinkpad_acpi/dytc_lapmode \
    && "$(systemctl is-enabled thermald.service 2>/dev/null)" == "enabled" ]]; then
    info "thermald is enabled but exits on dytc thinkpads - safe to disable"
  fi

  n="$(journal_count "Failed to exchange Hello" --user -b)"
  [[ "$n" -gt 0 ]] && warn "syncthing: $n failed peer handshakes this boot - a peer rejects this device"
}

check_security() {
  local ports p rc lock mins mode
  local -a wide=()

  if command -v firewall-cmd >/dev/null 2>&1 \
    && ports="$(timeout 10 firewall-cmd --list-ports 2>/dev/null)"; then
    for p in $ports; do
      [[ "$p" =~ ^([0-9]+)-([0-9]+)/ ]] || continue
      (( BASH_REMATCH[2] - BASH_REMATCH[1] >= 1000 )) && wide+=("$p")
    done
    if [[ "${#wide[@]}" -gt 0 ]]; then
      warn "firewall default zone opens ${wide[*]} - narrow it, or use the public zone on untrusted wifi"
    else
      ok "firewall default zone opens no wide port ranges"
    fi
  fi

  rc="$HOME/.config/kscreenlockerrc"
  if [[ -f "$rc" ]]; then
    lock="$(sed -n '/^\[Daemon\]/,/^\[/s/^Autolock=//p' "$rc" | tail -n1)"
    mins="$(sed -n '/^\[Daemon\]/,/^\[/s/^Timeout=//p' "$rc" | tail -n1)"
    if [[ "$lock" == "false" || "$mins" == "0" ]]; then
      warn "screen auto-lock off - system settings > screen locking"
    else
      ok "screen auto-lock after ${mins:-5} min"
    fi
  fi

  if [[ -d "$HOME/.ssh" ]]; then
    mode="$(stat -c %a "$HOME/.ssh")"
    if [[ "$mode" == "700" ]]; then
      ok "ssh dir mode 700"
    else
      warn "ssh dir mode $mode - run: chmod 700 ~/.ssh"
    fi
  fi
}

check_packages() {
  local -a extra=() ime=()

  command -v rpm >/dev/null 2>&1 || return 0

  # rpm -q prints "package x is not installed" on stdout, so filter it
  mapfile -t extra < <(rpm -q --qf '%{NAME}\n' libva-intel-driver \
    open-vm-tools virtualbox-guest-additions qemu-guest-agent spice-vdagent \
    livesys-scripts kde-l10n linux-atm-libs libvisual 2>/dev/null \
    | grep -v ' is not installed')
  if [[ "${#extra[@]}" -gt 0 ]]; then
    warn "not needed on this laptop: ${extra[*]}"
  else
    ok "no vm-guest, live-image or legacy leftovers"
  fi

  if rpm -q fcitx5 >/dev/null 2>&1; then
    mapfile -t ime < <(rpm -q --qf '%{NAME}\n' ibus imsettings 2>/dev/null \
      | grep -v ' is not installed')
    [[ "${#ime[@]}" -gt 0 ]] \
      && warn "${ime[*]} installed next to fcitx5 - imsettings fails at login"
  fi
}

check_desktop() {
  local f exec cmd size re='flatpak run (--[^ ]+ )*([A-Za-z0-9._-]+)'
  local -a bad=()

  # autostart entries whose program is gone fail at every login
  for f in "$HOME"/.config/autostart/*.desktop; do
    [[ -f "$f" ]] || continue
    grep -qx 'Hidden=true' "$f" && continue
    exec="$(sed -n 's/^Exec=//p' "$f" | head -n1)"
    if [[ "$exec" =~ $re ]]; then
      [[ -d "/var/lib/flatpak/app/${BASH_REMATCH[2]}" \
        || -d "$HOME/.local/share/flatpak/app/${BASH_REMATCH[2]}" ]] \
        || bad+=("$(basename "$f")")
    else
      cmd="${exec%% *}"
      [[ -z "$cmd" ]] || command -v "$cmd" >/dev/null 2>&1 || bad+=("$(basename "$f")")
    fi
  done
  [[ "${#bad[@]}" -gt 0 ]] && warn "autostart entries with no program: ${bad[*]}"

  # with kwin starting fcitx5, these vars push apps off the wayland
  # input protocol (fcitx5 wiki); /etc/profile.d/fcitx5.sh sets them
  if [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]] \
    && grep -qs '^InputMethod' "$HOME/.config/kwinrc" \
    && [[ -n "${GTK_IM_MODULE:-}${QT_IM_MODULE:-}" ]]; then
    warn "GTK_IM_MODULE/QT_IM_MODULE set while kwin runs the input method - unset them in ~/.config/plasma-workspace/env/"
  fi

  if [[ -d "$HOME/.local/share/Trash" ]]; then
    size="$(timeout 20 du -sk "$HOME/.local/share/Trash" 2>/dev/null | awk '{print int($1 / 1048576)}')"
    if [[ "$size" =~ ^[0-9]+$ ]]; then
      if (( size >= 5 )); then
        warn "trash holds ${size}G - empty it"
      else
        ok "trash under 5G"
      fi
    fi
  fi
}

printf 'ThinkPad X13 Gen 3 - status\n'

# kernel log of the current boot, read once. empty when journalctl is
# unavailable, which keeps every log check below silent.
KLOG=""
if command -v journalctl >/dev/null 2>&1; then
  KLOG="$(timeout 10 journalctl -b -k --no-pager 2>/dev/null || true)"
fi

# hardware: each component, its driver, firmware and settings
section "Platform"; check_platform
section "CPU"; check_cpu
section "Memory"; check_memory
section "GPU and display"; check_gpu
section "Video acceleration"; check_accel
section "Sound"; check_sound
section "Microphone"; check_microphone
section "Wi-Fi"; check_wifi
section "Bluetooth"; check_bluetooth
section "Keyboard and pointing"; check_input
section ""
check_touchpad
section "USB and Thunderbolt"; check_usb
section "Storage"; check_storage
section "Drivers and firmware"; check_drivers
section ""
check_battery

# this repo's tweaks
check_speakers
check_mic
check_power
check_suspend_cpu
check_bios
check_kernel_log
check_browser

# system
section "Services"; check_services
section "Security"; check_security
section "Packages"; check_packages
section "Desktop and home"; check_desktop

printf '\n'
if [[ "$problems" -gt 0 ]]; then
  echo "$problems component check(s) need attention."
  exit 1
fi
if [[ "$warnings" -gt 0 ]]; then
  echo "All tweaks applied, but see the warnings above."
  exit 0
fi
echo "All tweaks applied."
exit 0
