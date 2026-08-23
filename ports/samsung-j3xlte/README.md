# postmarketOS port: Samsung Galaxy J3 2016 (SM-J320M, `j3xlte`)

An unofficial downstream port, built because the phone had no port at all: the
`pmaports` tree ships `j3xnlte` (SM-J320FN, archived) and `j3ltetw` (SM-J320YZ,
Qualcomm), and neither boots on a J320M.

```
SoC       Spreadtrum SC9830I (sharkls), armv7, 4x Cortex-A7
RAM       1.4 GB          Storage  8 GB eMMC
Board     rev07 (ro.revision=7)     Kernel  3.10.100 downstream
WiFi      Spreadtrum SC2331 (SDIO + UART firmware loader)
```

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

## Unfinished: firmware load

The firmware (`sc2331_fdl.bin`, `sc2331_fw.bin`, extracted from the stock
Android `/system/etc/firmware`) is loaded by `/system/bin/download`, a stock
Samsung binary. Strings in it show the sequence:

1. `/dev/power_ctl`, `ioctl(_IO('z',1))` — power on, with retries
2. `/dev/ttyS0` at 115200 — BSL handshake (`CMD_CONNECT`, `DATA_START`,
   `DATA_END`, `EXEC`), which is how the FDL actually reaches the chip
3. `/dev/download` — the main image, in ≤129 KB writes
4. `/proc/mdbg/loopcheck` — liveness

Writing the images straight to `/dev/download` does not work: the write blocks
forever on *SDIO dev not ready*, because the chip only joins the SDIO bus after
the UART stage. The stock binary runs under a minimal Android chroot (bionic
linker plus `libc/libcutils/libm/libstdc++` from the same firmware dump) and
gets as far as the UART exchange, then trips over `marlin_sdio` already being
registered by an earlier attempt.

Current state: the driver sends commands and every one times out with
`rsp timeout`, so the command channel is not up. What is left is running the
stock loader once, on a clean boot, before anything else touches the chip.
