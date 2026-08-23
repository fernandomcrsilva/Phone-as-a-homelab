# postmarketOS port: Samsung Galaxy J3 2016 (SM-J320M, `j3xlte`)

An unofficial downstream port, built because the phone had no port at all: the
`pmaports` tree ships `j3xnlte` (SM-J320FN, archived) and `j3ltetw` (SM-J320YZ,
Qualcomm), and neither boots on a J320M.

```
SoC       Spreadtrum SC9830I (sharkls), armv7, 4x Cortex-A7
RAM       1.4 GB          Storage  8 GB eMMC
Board     rev07 (ro.revision=7)     Kernel  3.10.100 downstream
WiFi      Spreadtrum SC2331 (SDIO + UART firmware loader) — working
```

Status: boots, WiFi associates and survives reboots, runs AdGuard Home as a
second DNS resolver for the network.

## Using these aports

The shared patches are checked in as real files rather than the symlinks
`pmaports` uses, so both package directories can be dropped straight into a
`pmaports` checkout:

```sh
cp -r device-samsung-j3xlte linux-samsung-j3xlte "$(pmbootstrap config aports)/device/testing/"
pmbootstrap build --arch=armv7 linux-samsung-j3xlte
pmbootstrap config device samsung-j3xlte
pmbootstrap install --split
```

`linux-samsung-j3xlte` expects `sc2331-driver.tar.gz` next to its `APKBUILD`
(19 files, see *WiFi driver* below). It is not committed here because it is
vendor code from another repository.

## What each fix in these aports is for

Every one of these was a boot failure or a build failure, in the order they
were hit.

**Kernel source.** Same fork as the `j3xnlte` port
(`djeman/android_kernel_samsung_sharkls`), which already carries
`j3xlte_defconfig` and `sprd-scx35l_sharkls_j3xlte_rev07.dts`. The port is
therefore a variant of an existing package rather than a port from scratch.

**`config`: `MACH_J3XLTE=y`, NFC off.** The J320M has no NFC; the `j3xnlte`
config enables PN547.

**`config`: `CONFIG_SC2331=y`.** The WiFi driver is built in rather than a
module: `downstreamkernel_package.sh` only packages `vmlinuz` and `dt.img`, so
a `.ko` would never reach the rootfs.

**`config`: `loop.max_part=8` in `CONFIG_CMDLINE`.** With `CMDLINE_EXTEND=y`
this survives the bootloader appending its own arguments. Needed because this
kernel's loop driver cannot scan partitions inside an image; see *split image*.

**`mdbg-sdio-read-export.patch`.** The vendor `sc2331` driver calls
`mdbg_sdio_read()`, which the fork declares `LOCAL` in
`drivers/misc/mdbg/mdbg_sdio.c`, so `vmlinux` fails to link. The patch makes it
`PUBLIC`.

**`deviceinfo`: `initfs_compression="gzip"`.** pmbootstrap defaults to zstd;
this kernel only has `CONFIG_RD_GZIP`. A zstd initramfs is a silent bootloop
with the Samsung logo on screen.

**`deviceinfo`: `flash_heimdall_partition_rootfs="SYSTEM"`.** With a
single-image install, the initramfs must find `/boot` and `/` as subpartitions
inside `SYSTEM`, and it does that with `losetup -P`. On this kernel every read
of the loop device returns `Buffer I/O error` and the partition table is never
read, so `mount_subpartitions` fails and the boot ends in the debug shell.
`--split` writes a bare ext4 filesystem to `SYSTEM` instead, which the
initramfs finds by label.

## Flashing quirks

**Sparse conversion is mandatory.** `heimdall flash --SYSTEM root.img` with a
raw 175 MB image fails around 35% with *Failed to confirm end of file transfer
sequence*. pmbootstrap normally converts the image first, which is skipped when
flashing by hand:

```sh
img2simg root.img root-sparse.img
sm_sparse_image_tool.py samsungify --strategy 1 root-sparse.img root-samsung.img
heimdall flash --SYSTEM root-samsung.img
```

**ext4 features.** `mkfs.ext4` from a current e2fsprogs writes `metadata_csum`,
`orphan_file` and `journal_checksum_v3`; the 3.10 kernel refuses the filesystem
with *unsupported optional features (2000)* and the initramfs stops at *unable
to mount root partition*. pmbootstrap only passes `-O ^metadata_csum` for
devices it recognises as downstream, which this port is not. Fix the image
before flashing:

```sh
tune2fs -O ^metadata_csum,^metadata_csum_seed,^orphan_file root.img
tune2fs -O ^has_journal root.img && tune2fs -j -J size=16 root.img
e2fsck -fy root.img
```

**A dead Download Mode session cannot be reused.** After a failed transfer
heimdall reports *Protocol initialisation failed*; the phone has to be powered
off (Power + Volume Down, ~10 s) and put back into Download Mode by hand.

## WiFi

The `j3xnlte` wiki page lists WiFi as not working, and its kernel config points
at Broadcom `bcmdhd` firmware paths. That is the wrong chip: this hardware is a
Spreadtrum SC2331, whose driver lives in the same kernel fork but is commented
out of `drivers/net/wireless/{Makefile,Kconfig}` and stripped down to
`sc2331_mem_alloc/`.

The complete driver (19 files) is in
`diepquynh/android_kernel_samsung_coreprimeve3g`, another SC2331 device. The
`APKBUILD` restores it in `prepare()` and re-enables both build system entries.
One source edit is needed: `wlan_tcp.c` defines a non-static `time_d_value()`
that collides with the same symbol in `drivers/misc/sdiodev/sdio_dev.c`.

With that, `wlan0` and `p2p0` appear and `iw list` reports a real `phy0`. The
chip itself still needs its firmware, and that part is unfinished — see below.

## Loading the firmware

The firmware is loaded by `/system/bin/download`, a stock Samsung binary, which
runs under a minimal Android chroot in `/opt/andled`: the bionic linker plus
`libc`, `libcutils`, `libm` and `libstdc++` from the same firmware dump, and
`/dev`, `/proc`, `/sys` bind-mounted in. It powers the chip through
`/dev/power_ctl`, pushes the FDL over `/dev/ttyS0` at 115200 with a BSL
handshake, then writes the image through `/dev/download`.

Four things have to be right, and each one fails silently in a different way:

**The chroot needs `connectivity_calibration.ini` and `connectivity_configure.ini`**
from the stock `/system/etc`. Without them the loader still exits zero, but it
only writes a 4 KB calibration block — the kernel log shows a single
`sprd_download_sdio_write size: 4096` instead of the 128 KB blocks of a real
transfer. The chip then answers scans and rejects every association, because
receive works and transmit is uncalibrated.

**The first attempt after a cold boot always fails.** It resets the chip, sets
the UART to 115200, then powers it back down. Calling `wcnctl on` and running
the loader again succeeds. The service retries up to four times and checks the
kernel log for `sdio_write size: 131080` to know a full transfer happened.

**Bind the driver after the chip is live, never before.** A driver bound to a
dead chip stays registered, every command ends in `rsp timeout`, and the second
`open()` of `/dev/download` fails with *marlin_sdio is already registered*.

**The MAC address comes from a file.** `mac_addr_cfg()` reads
`/data/misc/wifi/wifimac.txt` and calls `random_ether_addr()` when it is
missing, so the interface gets a new locally-administered address on every
load. The factory MAC is in the `efs` partition:

```sh
mount -o ro /dev/mmcblk0p17 /mnt/efs && cat /mnt/efs/wifi/.mac.info
```

Write it lowercase into `/data/misc/wifi/wifimac.txt` before binding the driver.

`wcnctl.c` here is the small helper for the power ioctls (`_IO('z', 1..3)`),
cross-compiled static for armv7.

## Userspace quirks on a 3.10 kernel

**wpa_supplicant.** The packaged service also starts a P2P device, which this
driver does not implement, and then reports failure. A service that runs
`wpa_supplicant -i wlan0 -D nl80211` alone works. The modern supplicant also
logs `IEEE 802.11 element parse failed` against this driver; it is noise, the
association still completes.

**Ambient capabilities do not exist here.** They arrived in Linux 4.3. Any
service run through `supervise-daemon --capabilities` — AdGuard Home's packaged
init script, for one — dies before writing a log line. The fix is a plain
`start-stop-daemon` plus the file capability on the binary:

```sh
setcap cap_net_bind_service=+eip /usr/bin/adguardhome
```

**Tailscale** has the mirror problem: its packaged service uses
`supervise-daemon`, which loses `tailscaled` immediately on this build.
`start-stop-daemon` with `command_background` keeps it running.

**The charge cap is `store_mode`, not `batt_full_capacity`.** This kernel has no
`batt_full_capacity`; the Samsung retail switch does the same job. With
`store_mode=1`, `sec_battery.c` stops charging at `STORE_MODE_CHARGING_MAX` and
resumes at `STORE_MODE_CHARGING_MIN` — 70 and 60 here, since
`CONFIG_CHARGING_VZWCONCEPT` is off, which would make it 35/30 instead. The cut
only fires while the status is `Charging`, so a battery already sitting at 100%
drifts down on its own before the band takes over.

**Do not blank the framebuffer while `msm-fb-refresher` runs.** It repaints
forever, fills the kernel log with `sprdfb_pan_display: Invalid Device status`
and burns a core. Remove it from the `boot` runlevel if the phone is headless.
