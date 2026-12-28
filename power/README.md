# Power tuning

WiFi and audio-codec power save.

| Setting | After |
|---|---|
| WiFi power save (`wlan0`) | on |
| Audio codec power save (`snd_hda_intel`) | on, 1s idle timeout |

## Install
```bash
sudo ./install.sh
```

## Re-measuring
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
`drivers/i2c/i2c-core-acpi.c`. Kernel 7.3.4-300.fc45 still lacks `ELAN0676`
(7.2.9 carried only `DLL0945`, `ELAN0678`, `ELAN06FA`), and no patch is upstream yet - the ThinkPad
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
