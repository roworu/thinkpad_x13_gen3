# Power tuning

| Script | What it does |
|---|---|
| `install.sh` | WiFi power save on |
| `reboot-fixes.sh` | suspend fix, battery limit, zram size and swap settings |
| `suspend-watch.sh` | logs every suspend, changes nothing |

## Install
```bash
sudo ./install.sh
sudo ./reboot-fixes.sh apply
# reboot, then:
./reboot-fixes.sh verify
sudo ./reboot-fixes.sh suspend-test 5
```

## Failed suspends

**Symptom:** about half of the suspends failed (16 of 33 in one boot), with this
in `journalctl -k`:
```
PM: Some devices failed to suspend, or early wake event detected
```

**How it was found:** `/sys/power/suspend_stats` showed errno -16 (EBUSY) but no
device. The `wakeup_count` files in `/sys/class/wakeup/*/` showed who sent wake
events: only the Thunderbolt devices `0000:00:0d.0` (39), `0d.2` (36) and `0d.3`
(33). USB (`14.0`), the NVMe port (`06.0`) and the Thunderbolt ports (`07.x`)
had none.

**Fix:** a udev rule sets `power/wakeup` to `disabled` on those three devices.
It matches `bind` as well as `add`, in case the driver turns wakeup back on when
it loads. Lid and power button still wake the laptop. Do not use
`/proc/acpi/wakeup` for this: writing to it toggles the state.

**Result** (kernel 7.3.11, 2026-12-30): 1 of 21 attempts failed. That one was
retried in the same second and then slept. Its cause is not proven, but the
`0d.0` and `0d.3` ACPI wake sources still count events with wakeup disabled.
One night of 13.5 hours took the battery from 80% to 74%, 99.9% of it in deep
sleep.

Unplugging the charger with the lid closed also wakes the laptop. It goes back
to sleep after about 10 seconds.

**Undo:** delete `/etc/udev/rules.d/99-thunderbolt-nowake.rules` and reboot.

### Measuring

Run `./suspend-watch.sh`, use the lid as usual, stop with `Ctrl+C`. The log is
`~/.local/state/suspend-watch.log`.

- Lines get the time of the wake-up, because the script is frozen during sleep.
  The kernel log has the exact time of a failure.
- `deep` far below `slept` means it slept but kept using power. It is read from
  `low_power_idle_system_residency_us`, because `total_hw_sleep` wraps every
  4295 s.
- `woken by acpi` covers the lid, power button and charger.

## Battery limit

The 80% charge limit was once found back at 100%. A systemd unit now sets it on
every boot. Change `LIMIT` in `reboot-fixes.sh` for another value.

## zram

The host had a 64G zram on 15G of RAM, with swap settings meant for disks. zram
is now the size of RAM, with `swappiness` 180 and `page-cluster` 0.

## Slow CPU

If the CPU stays at 800 MHz, check the power profile: `power-saver` turns turbo
off. Pick Balanced in the Plasma power applet.

## Re-measuring power use
```bash
sudo powertop --html=report.html --time=15
```

## Touchpad (ELAN0676:00, 04F3:3195)

Open elan fault, not fixable from this repo: libinput keeps discarding
implausible reports (`kernel bug: Touch jump detected and discarded`, logged by
the compositor). At least 13 discards between 2026-09-22 and 2026-10-12, at
boot and mid-session, so they are not only resume artefacts (libinput rate
limits the message to 5 per 24 h, the count is a floor).

The cure upstream uses for this elan family is forcing the ACPI I2C bus to
100 kHz: the `i2c_acpi_force_100khz_device_ids` table in
`drivers/i2c/i2c-core-acpi.c`. Kernel 7.3.11-300.fc45 still lacks `ELAN0676`, and no patch is upstream yet - the ThinkPad
X13 Gen 2 report (same panel, ACPI declares 400 kHz / `0x00061A80`) is waiting
for a 100 kHz test before the entry is added. Testing needs a built kernel
(`CONFIG_I2C=y`, no module to patch), so it belongs upstream, not here.

Check whether a kernel carries the entry:
```bash
img=/boot/vmlinuz-$(uname -r)   # zstd-compressed on fedora
off=$(LC_ALL=C grep -abo -U -m1 $'\x28\xb5\x2f\xfd' "$img" | cut -d: -f1)
tail -c +$((off+1)) "$img" | zstd -dc | strings | grep -x ELAN0676
```

No udev workaround is installed. Pinning the device to `power/control=on` only
does something when a driver autosuspends it, and here none does - both the i2c
client and the hid device report runtime pm as disabled:
```bash
cat /sys/bus/i2c/devices/i2c-ELAN0676:00/power/runtime_status
cat /sys/bus/hid/devices/0018:04F3:3195.0001/power/runtime_status  # unsupported
```
If a kernel ever enables runtime pm here, this rule is the thing to try:
```
ACTION=="add", SUBSYSTEM=="i2c", ENV{MODALIAS}=="acpi:ELAN0676:*", ATTR{power/control}="on"
```

`i2c_hid_get_input: incomplete report` after resume is the same known elan
issue; none in the journal here yet.

Measure with `./status.sh` - the touchpad section counts the discards of the
current boot. Expect zero once the kernel quirk lands.
