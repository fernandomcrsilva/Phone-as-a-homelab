# Phone as a Homelab

Turn an old Android phone into a real home server with postmarketOS: network file storage,
a web file manager, network-wide ad blocking, remote access, monitoring, and encrypted
backup to object storage.

This is a step by step guide, written from an actual build on a Samsung Galaxy S10+
(SM-G975F, Exynos 9820) with a broken touchscreen. Every command here was run on that
device. Where something failed, the failure is documented too, because the failures cost
far more time than the successes.

## What you end up with

| Service | Purpose | Port |
|---|---|---|
| Samba | file sharing on the local network | 445 |
| filebrowser | web file manager (upload, preview, download) | 8080 |
| AdGuard Home | network-wide DNS ad blocking | 80, 53 |
| netdata | real-time monitoring | 19999 |
| Tailscale | remote access without opening router ports | n/a |
| restic | encrypted daily backup to object storage | n/a |

Measured on the finished build:

- **Write:** 60.8 MB/s · **Read:** 49.3 MB/s (5 GHz WiFi, over SSH)
- **Latency:** 4 ms
- **Power draw:** 0.39 W idle (an idle Raspberry Pi 4 draws 3 to 5 W)
- **Temperature:** 30 to 36 °C
- **Battery:** roughly a day unplugged, so the phone is its own UPS

## Before you start

**Hardware.** A phone with a [postmarketOS port](https://wiki.postmarketos.org/wiki/Devices),
a USB cable, and a Linux desktop. A broken screen is fine. A broken *charging port* is not.

**Accept these costs.** Unlocking the bootloader permanently blows Knox on Samsung devices
and voids the warranty. Your data on the phone will be erased. The phone must be yours.

**Know the limitation.** Most Docker images have no `arm64` build. This guide sets up
services that exist as native packages. If your plan depends on Docker images, check
architecture support first, because this is the constraint people discover last.

**Battery warning.** A phone charging 24/7 will swell over months. Step 13 caps charging,
and it is not optional for a device you intend to forget about.

---

## Step 1: Install postmarketOS

Install `pmbootstrap` from your distribution, then:

```sh
pmbootstrap init      # pick your device, choose "none" for the UI
pmbootstrap install   # set the user password when asked; remember it
```

**Add your SSH key before installing.** `pmbootstrap` embeds `~/.ssh/id_*` into the image.
If you only have keys with other names, it silently embeds nothing and you get a system
that boots but refuses every login:

```sh
ssh-keygen -t ed25519 -f ~/.ssh/homelab -N "" -C "homelab"
cp ~/.ssh/homelab.pub ~/.ssh/id_ed25519.pub   # so pmbootstrap finds it
```

**If your device port lives in `device/archived/`,** copy the three packages
(`device-*`, `linux-*`, `firmware-*`) into `device/testing/` and **delete the originals**.
A package present in two folders makes `pmbootstrap` abort with "found in multiple aports
subfolders".

## Step 2: Flash the device

Enter Download Mode. On Samsung: **Volume Down + Bixby + Power**, held for about 10
seconds. With a broken screen this is blind, so watch the desktop instead:

```sh
watch -n1 'lsusb | grep -i samsung'
```

Flash with `heimdall` or `odin4`. Then generate the images and write them:

```sh
pmbootstrap export
```

**`odin4` fails on large files.** It dies with `ioctl bulk write Fail: Connection timed
out` around 50% of a 503 MB image, leaving a corrupted partition. It handles small images
(under ~60 MB) fine. So use it only for the boot image and TWRP, and flash everything
larger through TWRP itself:

```sh
odin4 -a twrp.tar -d /dev/bus/usb/XXX/YYY   # odin4 -l lists the device
```

Reboot into recovery (**Volume Up + Bixby + Power**), then push the big images over ADB.
TWRP gives passwordless root, `adb push` at ~35 MB/s and `dd` at 157 MB/s:

```sh
adb push rootfs.img /tmp/rootfs.img
adb shell 'dd if=/tmp/rootfs.img of=/dev/block/by-name/userdata bs=4M; sync'
```

**Always verify by reading back**, because a silent corruption here costs an entire
debugging session later:

```sh
sha256sum rootfs.img
adb shell 'dd if=/dev/block/by-name/userdata bs=1 count=SIZE | sha256sum'
```

## Step 3: Stop the reboot loop

**Symptom:** the system boots, SSH answers, then the device resets every two to four
minutes, forever.

**Cause:** downstream Android kernels ship `CONFIG_BOOTPARAM_HUNG_TASK_PANIC=y`. Any task
blocked longer than the timeout panics the kernel.

**The trap:** the obvious fix is `hung_task_panic=0` in the boot image cmdline. It does not
work on Samsung devices. The bootloader discards your cmdline and injects its own. Check
with `cat /proc/cmdline`: you will see only `androidboot.*` parameters. Six reflashes were
spent on this before anyone read that file.

**The fix that works** is in userspace. From TWRP recovery, mount the root partition and
write the file directly:

```sh
adb shell
mkdir -p /mnt/r && mount -t ext4 /dev/block/by-name/userdata /mnt/r
mkdir -p /mnt/r/etc/sysctl.d
printf 'kernel.hung_task_panic = 0\nkernel.hung_task_timeout_secs = 0\n' \
  > /mnt/r/etc/sysctl.d/99-hungtask.conf
sync && umount /mnt/r
```

The `sysctl` service already runs in the `boot` runlevel, well within the 120 s timeout.
Reboot and confirm:

```sh
cat /proc/sys/kernel/hung_task_panic   # must print 0
uptime                                  # must keep growing past 5 minutes
```

## Step 4: Get SSH working

The phone comes up on `172.16.42.1` over the USB cable. If key authentication is refused
even with the right key, the cause is almost always **home directory permissions**: sshd's
`StrictModes` rejects keys when the home directory is group or world writable.

```sh
ssh user@172.16.42.1    # password from pmbootstrap install
mkdir -p ~/.ssh
echo "ssh-ed25519 AAAA... your-key" >> ~/.ssh/authorized_keys
chmod 755 ~            # this line is the one people miss
chmod 700 ~/.ssh
chmod 600 ~/.ssh/authorized_keys
sync
```

## Step 5: Expand the filesystem

The installed root filesystem is far smaller than the partition. Expand it in place:

```sh
sudo resize2fs /dev/sda31    # use your root partition
df -h /
```

Do this **online, on the running system**. TWRP ships `e2fsprogs` from 2016, which refuses
modern filesystem features.

## Step 6: Give the phone internet (temporarily)

Over USB the phone reaches only your desktop. To install packages before WiFi works, share
the connection from the desktop:

```sh
# on the desktop, replace eth0 with your internet interface
sudo sysctl -w net.ipv4.ip_forward=1
sudo iptables -t nat -A POSTROUTING -s 172.16.42.0/24 -o eth0 -j MASQUERADE
sudo iptables -I FORWARD -i usb0 -o eth0 -j ACCEPT
sudo iptables -I FORWARD -i eth0 -o usb0 -j ACCEPT
```

```sh
# on the phone
sudo ip route add default via 172.16.42.2
echo nameserver 1.1.1.1 | sudo tee /etc/resolv.conf
sudo apk update
```

These rules vanish on reboot, which is fine. They are scaffolding for the next step. If you
later decide the cable should be the permanent uplink, see
[Optional: route the phone's internet over USB](#optional-route-the-phones-internet-over-usb).

## Step 7: Connect to WiFi

**The trap:** `iwlist` and `iwconfig` report `no wireless extensions` and `Interface
doesn't support scanning`. This looks exactly like broken hardware and is not. Samsung's
`bcmdhd` driver speaks nl80211, not the old wireless extensions API. Use `iw`:

```sh
sudo apk add iw wpa_supplicant
sudo ip link set wlan0 up
sudo iw dev wlan0 scan | grep SSID
```

Firmware usually ships preinstalled (check `/lib/firmware/postmarketos/`). The interface is
just down.

Generate the configuration on your **desktop**, so the passphrase becomes a hash and never
appears in a remote command or shell history:

```sh
wpa_passphrase "YOUR_SSID" > wpa.conf     # prompts for the passphrase
sed -i '/^\s*#psk=/d' wpa.conf            # remove the plaintext comment it leaves
sed -i '/^\s*ssid=/a\\tscan_ssid=1' wpa.conf   # finds hidden and 5 GHz networks
scp wpa.conf user@172.16.42.1:/tmp/
```

```sh
# on the phone
sudo cp /tmp/wpa.conf /etc/wpa_supplicant/wpa_supplicant.conf
sudo chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
sudo rc-update add wpa_supplicant default
sudo rc-service wpa_supplicant start
```

**Disable WiFi power save.** Without this, ping swings between 70 and 255 ms, which makes
the NAS feel broken:

```sh
printf '#!/bin/sh\niw dev wlan0 set power_save off\n' \
  | sudo tee /etc/local.d/wifi-powersave.start
sudo chmod 755 /etc/local.d/wifi-powersave.start
sudo rc-update add local default
sudo /etc/local.d/wifi-powersave.start
```

## Step 8: Make the address stable

Nothing requests an IP at boot yet: the earlier `udhcpc` run was manual. Declare the
interface so networking starts on its own:

```sh
printf 'auto lo\niface lo inet loopback\n\nauto wlan0\niface wlan0 inet dhcp\n' \
  | sudo tee /etc/network/interfaces
sudo rc-update add networking default
```

Then reserve the address **on your router** (look for "DHCP reservation" or "IP binding")
using the phone's MAC. Prefer this over a static IP on the device: the router then knows
the address is taken and will never hand it to anything else.

From here on, use the LAN address instead of the USB one.

## Step 9: Samba file sharing

```sh
sudo apk add samba
sudo install -d -o $USER -g $USER -m 755 /srv/nas
```

`/etc/samba/smb.conf`:

```ini
[global]
   workgroup = WORKGROUP
   server string = Phone NAS
   netbios name = PHONENAS
   security = user
   map to guest = never
   server min protocol = SMB2
   use sendfile = yes
   load printers = no

[nas]
   path = /srv/nas
   browseable = yes
   read only = no
   valid users = YOUR_USER
   create mask = 0644
   directory mask = 0755
```

Keep `netbios name` at 15 characters or fewer, or Samba warns and network discovery
misbehaves.

```sh
sudo smbpasswd -a YOUR_USER      # this password is separate from the system one
sudo rc-update add samba default
sudo rc-service samba start
```

**If Samba refuses to start** with `cannot start samba as networking would not start`, the
`ifupdown` package pulled in by `wpa_supplicant-openrc` created a dependency on a
`networking` service that has no configuration. Step 8 already fixes this by creating
`/etc/network/interfaces`.

Test from the desktop:

```sh
smbclient -L //PHONE_IP -N
```

## Step 10: Web file manager

```sh
sudo apk add filebrowser
sudo mkdir -p /var/lib/filebrowser
sudo filebrowser config init -d /var/lib/filebrowser/filebrowser.db
sudo filebrowser config set -d /var/lib/filebrowser/filebrowser.db \
  --address 0.0.0.0 --port 8080 --root /srv/nas
sudo filebrowser users add admin admin --perm.admin -d /var/lib/filebrowser/filebrowser.db
```

**Trap A: the database allows one process at a time.** It is BoltDB. Running `config set`
while the service is up fails with a silent `timeout` and your change is lost. Always stop
the service first:

```sh
sudo rc-service filebrowser stop
sudo filebrowser config set ...
sudo rc-service filebrowser start
```

**Trap B: OpenRC's `conf.d` loses to the init script.** OpenRC sources
`/etc/conf.d/<service>` *before* running the init script, so any variable the init script
sets directly wins. `/etc/init.d/filebrowser` hardcodes
`command_user="filebrowser:filebrowser"`, so the service runs as the wrong user, cannot
read your files, and dies logging nothing at all. The only symptom is `status: crashed`.

```sh
sudo sed -i 's/^command_user=.*/command_user="YOUR_USER:YOUR_USER"/' /etc/init.d/filebrowser
```

**When a service crashes with an empty log,** declare log targets in `conf.d` to see the
real error, and point them at a directory the service user can write:

```sh
output_log="/var/log/filebrowser/out.log"
error_log="/var/log/filebrowser/err.log"
```

**Trap C: the icons render as words.** filebrowser 2.27.0 ships a CSS bundle containing a
literal `__VITE_ASSET__` placeholder where the icon font URL belongs, so the UI shows
`folder`, `file_upload` as text. Fix it with a branding override that embeds the font:

```sh
# on the desktop
curl -s -A "Mozilla/5.0" "https://fonts.googleapis.com/icon?family=Material+Icons" \
  | grep -oE 'https://[^)]*\.woff2' | head -1 | xargs curl -s -o mi.woff2
{ printf "@font-face{font-family:'Material Icons';font-style:normal;font-weight:400;font-display:block;src:url(data:font/woff2;base64,"
  base64 -w0 mi.woff2
  printf ") format('woff2');}\n"; } > custom.css
scp custom.css user@PHONE_IP:/tmp/
```

```sh
# on the phone
sudo install -d -o $USER -g $USER /var/lib/filebrowser/branding
sudo install -o $USER -g $USER /tmp/custom.css /var/lib/filebrowser/branding/custom.css
sudo rc-service filebrowser stop
sudo filebrowser config set -d /var/lib/filebrowser/filebrowser.db \
  --branding.files /var/lib/filebrowser/branding
sudo rc-service filebrowser start
```

Open `http://PHONE_IP:8080` and change the `admin`/`admin` password immediately.

## Step 11: Network-wide ad blocking

```sh
sudo apk add adguardhome
sudo rc-update add adguardhome default
sudo rc-service adguardhome start
```

This package is well built: it creates its own user, uses `supervise-daemon`, and declares
`cap_net_bind_service` so it can bind ports 53 and 80 without root. It works unmodified.

Open `http://PHONE_IP:3000` and complete the wizard. Port 3000 only exists during setup;
afterwards the interface moves to the port you chose. Seeing `NetworkError` in the browser
at that moment is the expected result of that move, not a failure.

**Tune what the wizard left behind.** The resulting configuration works, but it is not what
you want on a phone. Stop the service, edit `/var/lib/adguardhome/AdGuardHome.yaml`, start
it again. The keys that matter:

```yaml
dns:
  upstream_dns:                        # plain UDP, see "encrypted upstreams" below
    - 9.9.9.9                          # Quad9 "secured": malware blocklist + DNSSEC
    - 149.112.112.112
  bootstrap_dns: [9.9.9.9, 149.112.112.112, 2620:fe::fe, 2620:fe::9]
  enable_dnssec: true                  # validated locally, whatever the transport
  cache_size: 33554432                 # 32 MB; the 4 MB default is nothing
  cache_ttl_min: 60                    # keeps TTL-5s records from hammering the upstream
  cache_optimistic: true               # answer from stale cache, refresh in background
  ratelimit: 100                       # the default 20 returns SERVFAIL on heavy pages
  allowed_clients:                     # not optional, see below
    - 127.0.0.0/8
    - 10.0.0.0/8
    - 172.16.0.0/12
    - 192.168.0.0/16
    - 100.64.0.0/10                    # Tailscale
querylog:
  enabled: true
  file_enabled: false                  # in RAM only
  size_memory: 5000
  interval: 6h
```

The wizard's default upstream, `dns10.quad9.net`, is Quad9's *unsecured* endpoint: no
malware blocking, no DNSSEC validation. The `9.9.9.9` pair above is the *secured* one and
gives you both. A single upstream is also a single point of failure, hence the second
address.

**Encrypted upstreams cost more than they look like they cost.** DoH and DoT are the
obvious choice and this build ran them for weeks: `https://dns.quad9.net/dns-query` plus
`tls://dns.quad9.net`. Median latency looks fine that way, which is why the problem hides.
The damage is in the tail, where TLS handshakes on a phone-class CPU land:

| p90 / worst case | DoH + DoT | plain UDP |
|---|---|---|
| Galaxy S10+ | 75 ms / 104 ms | **23 ms / 63 ms** |
| Galaxy J3 2016 | 75 ms / 269 ms | **34 ms / 73 ms** |

Medians barely moved (26 → 25 ms on the J3). Only the tail changed, and the tail is what
gets experienced as "the network is weird sometimes". Measure with *random* subdomains —
`$RANDOM.example.com` — because any repeated name is answered from cache and every resolver
looks equally fast.

What you give up is real but narrower than it sounds: your ISP can see which names you look
up again. What you keep is everything else — `9.9.9.9` is still Quad9's malware-blocking
endpoint, and `enable_dnssec: true` validates locally regardless of transport, which you can
prove with `nslookup dnssec-failed.org <phone>` returning SERVFAIL. If the privacy of the
query itself matters more to you than the tail, keep the encrypted upstreams: the tradeoff
is the point, not the recommendation.

**The query log is not the problem, the disk writes are.** Every guide tells you to turn it
off, and then you have no way to answer "why doesn't this site load" on the one evening it
matters. Keep it enabled with `file_enabled: false`: the last few thousand queries stay in
RAM and nothing touches the flash. Statistics can keep writing, they are aggregated and cheap.

**Your phone is an open resolver until you say otherwise.** An empty `allowed_clients`
means everyone, and a phone on IPv6 normally holds a *globally routable* address, so port
53 answers the internet regardless of what you did or did not forward on IPv4. That is a
DNS amplification reflector with your name on it, and nothing in the interface will hint at
it. Restricting the list to private ranges plus your Tailscale CGNAT range closes it in one
paste. If you also want IPv6 clients on the LAN, add your ISP-delegated prefix, and know
that it stops working the day your ISP changes it.

**Two blocklists past the built-in one are enough.** Keep the AdGuard DNS filter, add
[HaGeZi's Pro list](https://github.com/hagezi/dns-blocklists) and the Threat Intelligence
Feeds (Mini). That is about 12 MB of rules and costs roughly 50 MB of RAM, which the phone
has. More lists mainly buy you false positives.

Verify before you trust it, then check that nothing important broke:

```sh
dig @PHONE_IP doubleclick.net +short   # 0.0.0.0
dig @PHONE_IP cloudflare.com +dnssec   # flags must include "ad"
dig @PHONE_IP dnssec-failed.org        # SERVFAIL, proving validation really runs
```

Then loop your own critical domains through `dig @PHONE_IP` and look for `0.0.0.0`: your
bank, your government portal, your delivery apps, whatever the household actually uses.
Finding a false positive now takes a minute; finding it when someone is paying a bill costs
you the whole setup.

Then point your router's DHCP at the phone: set both primary and secondary DNS to its
address. Use the same address twice rather than adding a public resolver, otherwise clients
alternate between them and blocking works only half the time, which is miserable to debug.
The one worthwhile second address is another phone running this identical configuration, see
[Optional: a second DNS node](#optional-a-second-dns-node).

**The IPv6 trap.** Most routers advertise *themselves* as an IPv6 DNS server via Router
Advertisement, and clients prefer IPv6. Your blocking is then bypassed silently while
everything looks correctly configured. Verify:

```sh
resolvectl dns              # look for a stray fe80:: address
nslookup doubleclick.net    # must answer 0.0.0.0
```

ISP-supplied routers often expose no IPv6 setting at all. The reliable fix is pinning DNS
per client:

```sh
sudo nmcli con mod "Your Connection" ipv4.dns PHONE_IP \
  ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes
sudo nmcli con up "Your Connection"
```

On Android: WiFi, edit network, IP settings Static, DNS 1 set to the phone address. Do not
use the phone's global IPv6 address as your DNS: that prefix is delegated by your ISP and
can change without warning.

**Know the tradeoff.** The phone is now a single point of failure for name resolution. If
it goes down, nothing on the network resolves and it looks like the internet died. Recovery
is one field in the router, but tell the household first. The phone resolves through itself
too, so every AdGuard restart is a couple of seconds with no DNS for the services running
on it. If that bothers you, add a public resolver as a second `nameserver` in the phone's
`/etc/resolv.conf`, and expect DHCP to overwrite it eventually.

## Step 12: Remote access

```sh
sudo apk add tailscale
sudo rc-update add tailscale default
sudo rc-service tailscale start
sudo tailscale up --hostname=phonenas --accept-dns=false
```

Open the printed URL to authorize. Every service above becomes reachable from anywhere at
the Tailscale address, with no router ports opened. Expect around 34 MB/s instead of 60,
which is the WireGuard encryption overhead.

`--accept-dns=false` is deliberate: it stops Tailscale from rewriting `/etc/resolv.conf`.

## Step 13: Monitoring

```sh
sudo apk add netdata
sudo rc-update add netdata default
```

`/etc/netdata/netdata.conf`:

```ini
[db]
    mode = ram

[web]
    bind to = 0.0.0.0
```

`mode = ram` keeps metrics in memory instead of writing them continuously to storage that
cannot be replaced. You lose history across reboots and keep about an hour of live graphs.
Switch to `dbengine` only if you truly need long history.

Open `http://PHONE_IP:19999` for temperatures, per-core CPU, network and disk.

## Step 14: Cap the battery

A phone held at 100% charge forever will swell. On Samsung devices:

```sh
printf '#!/bin/sh\necho 60 > /sys/class/power_supply/battery/batt_full_capacity\n' \
  | sudo tee /etc/local.d/batt-limit.start
sudo chmod 755 /etc/local.d/batt-limit.start
sudo /etc/local.d/batt-limit.start
cat /sys/class/power_supply/battery/status   # becomes "Not charging"
```

This is the same mechanism as One UI's "Protect battery". Writing `0` removes the cap. If
your device lacks `batt_full_capacity`, look for `store_mode` in the same directory. The
value is a knob, not a constant: 60 is the least-wear point, and anything up to 70 trades a
little longevity for extra headroom during power cuts. Change it at runtime by writing the
same file, and keep the boot script in sync.

Other vendors expose different paths. Check `ls /sys/class/power_supply/battery/`.

## Step 15: Back up to object storage

Everything until here builds a server. This step is what makes the server disposable, which
matters because phone storage is soldered and cannot be replaced when it fails.

Use `restic` rather than a plain copy. It encrypts before uploading, so the storage provider
never sees your files, and it backs up incrementally, so a daily run costs seconds instead
of minutes.

```sh
sudo apk add restic
```

Create a bucket on any S3-compatible storage. Cloudflare R2 fits well here: 10 GB free, and
no egress fee, so restoring costs nothing. Note that R2 credentials for S3 access must be
created in the dashboard (R2, then Manage R2 API Tokens); the API only issues temporary
ones. Scope the token to that single bucket.

Store the credentials and a generated repository password on the device, readable only by
root:

```sh
sudo sh -c 'cat > /etc/r2-backup.env && chmod 600 /etc/r2-backup.env'   # paste, then Ctrl+D
# AWS_ACCESS_KEY_ID=...
# AWS_SECRET_ACCESS_KEY=...

sudo sh -c 'head -c 32 /dev/urandom | base64 | tr -d "/+=" | head -c 32 > /etc/restic-pass'
sudo chmod 600 /etc/restic-pass
```

**Save that password somewhere off the device, now.** Without it the backup is
unrecoverable, by you or by anyone else. It is the one thing a backup cannot restore.

Initialize the repository:

```sh
sudo sh -c '
set -a; . /etc/r2-backup.env; set +a
export RESTIC_PASSWORD_FILE=/etc/restic-pass
export RESTIC_REPOSITORY=s3:https://<account_id>.r2.cloudflarestorage.com/<bucket>
restic init'
```

Then create `/etc/periodic/daily/backup-nas` (mode 700). Back up the data **and** the
configuration, so a dead phone means reinstalling rather than reconstructing:

```sh
#!/bin/sh
set -e
set -a; . /etc/r2-backup.env; set +a
export RESTIC_PASSWORD_FILE=/etc/restic-pass
export RESTIC_REPOSITORY=s3:https://<account_id>.r2.cloudflarestorage.com/<bucket>

# a database inside a container needs a dump; copying its files cold is useless
mkdir -p /var/backups
if docker ps --format '{{.Names}}' | grep -qx n8n-db; then
    docker exec n8n-db pg_dump -U postgres --clean --if-exists n8n > /var/backups/n8n.sql
fi

restic backup \
    /srv/nas /var/backups/n8n.sql \
    /etc/samba/smb.conf /var/lib/adguardhome /var/lib/filebrowser \
    /etc/conf.d /etc/local.d /etc/periodic/daily /etc/network/interfaces \
    /etc/sysctl.d /etc/wpa_supplicant /etc/netdata/netdata.conf \
    --tag nas --host s10 --exclude-caches

restic forget --tag nas --host s10 \
    --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
```

**Leave the backup credentials out of the backup.** Storing `/etc/restic-pass` and
`/etc/r2-backup.env` inside the repository they unlock helps nothing during a restore (you
cannot reach the data without them) and only widens the damage if the repository leaks.

Alpine runs `/etc/periodic/daily` through `crond`, which may be stopped by default:

```sh
sudo rc-update add crond default
sudo rc-service crond start
```

**Then prove it restores.** A backup nobody restored is a guess:

```sh
sudo sh -c '
set -a; . /etc/r2-backup.env; set +a
export RESTIC_PASSWORD_FILE=/etc/restic-pass
export RESTIC_REPOSITORY=s3:https://<account_id>.r2.cloudflarestorage.com/<bucket>
restic check
restic restore latest --target /tmp/verify'
diff -r /srv/nas /tmp/verify/srv/nas && echo "restore is byte-identical"
```

Measured on this build: 447 MB uploaded in 3m23 the first time, then 6 seconds and a few
hundred KB per day once only configuration changes.

## Step 16: Verify it survives a reboot

Nothing is proven until it comes back on its own, because that is what happens on the first
power cut:

```sh
sudo reboot
```

Then confirm every piece:

```sh
uptime                                   # grows past a few minutes
cat /proc/sys/kernel/hung_task_panic     # 0
ip addr show wlan0 | grep "inet "        # same address as before
iw dev wlan0 get power_save              # off
rc-service samba status                  # started
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8080
```

Measure the real throughput while you are at it:

```sh
dd if=/dev/zero bs=1M count=200 | ssh -o Compression=no user@PHONE_IP \
  'dd of=/srv/nas/speedtest.bin bs=1M'
```

## Optional: a second DNS node

Step 11 leaves you with one resolver for the whole house, so every reboot of the main phone
is a few minutes of "the internet is down". A second phone running the *same* AdGuard
configuration removes that, and resolving names is the one job a small, old phone still does
well: a few MB of RAM, no disk to speak of, no CPU.

This section was written on a Galaxy J3 2016 sitting next to the S10+. It is a second node,
not a cluster: no orchestrator, no shared storage, no failover logic. Two independent
resolvers with identical rules is all a DNS client can actually use.

**First check that your phone has a port, because "J3 2016" is four different phones.** Boot
it into Android, enable USB debugging, and ask the device itself:

```sh
adb shell getprop ro.product.device
```

| Answer | postmarketOS port | What it means |
|---|---|---|
| `j3ltetw` | `device/testing`, aarch64 | SM-J320YZ, Snapdragon 410, mainline kernel, flashes with `fastboot` |
| `j3xnlte` | `device/archived`, armv7 | SM-J320FN, Spreadtrum SC8830, downstream; move it into `device/testing/` as in Step 1 |
| `j3xlte` | none | SM-J320M/J320H, the same SC8830 family, but no aport of its own |
| anything else | none | stop here, unless porting a device yourself is the project you wanted |

The number on the box (SM-J320…) is not enough: the same marketing name shipped with two
different SoC families and two CPU architectures. `ro.product.device` is the only answer
that matches a `pmaports` folder, and a *neighbouring* codename does not count. A `j3xlte`
shares its SoC with the archived `j3xnlte` aport and still needs its own kernel, DTB and
partition layout, which is a porting project rather than an afternoon. On an `armv7` device
that does have a port, every command below is unchanged: the packages simply come from the
`armv7` repository.

Then run Steps 1 to 8 on the second phone and stop there. It needs postmarketOS, WiFi, a
reserved address and SSH. It does not need Samba, filebrowser, netdata or restic: the whole
point is that this node stays boring enough to forget about.

**Install AdGuard, but do not run the setup wizard.** Copy the primary's configuration
instead, which is the only way the two blocklists are guaranteed to be identical, and which
carries over `allowed_clients`, the upstreams and the DNSSEC settings for free:

```sh
sudo apk add adguardhome
sudo rc-update add adguardhome default
```

```sh
# on the primary phone
sudo install -m 644 -o $USER /var/lib/adguardhome/AdGuardHome.yaml /tmp/ag.yaml
scp /tmp/ag.yaml user@SECOND_PHONE_IP:/tmp/ag.yaml && rm /tmp/ag.yaml
```

```sh
# on the second phone
sudo rc-service adguardhome stop 2>/dev/null
sudo cp /tmp/ag.yaml /var/lib/adguardhome/AdGuardHome.yaml
sudo chown "$(stat -c '%U:%G' /var/lib/adguardhome)" /var/lib/adguardhome/AdGuardHome.yaml
sudo chmod 600 /var/lib/adguardhome/AdGuardHome.yaml
sudo rc-service adguardhome start
```

The `stat` call copies whatever user the package created rather than assuming its name, and
the web interface comes up on the same port with the same password, because the bcrypt hash
travels inside the file. One key is worth checking after the copy:

```sh
grep -A2 bind_hosts /var/lib/adguardhome/AdGuardHome.yaml   # 0.0.0.0, not the primary's IP
dig @SECOND_PHONE_IP doubleclick.net +short                 # 0.0.0.0
dig @SECOND_PHONE_IP dnssec-failed.org                      # SERVFAIL
```

Now set the second address as the secondary DNS in your router's DHCP, replacing the
duplicate from Step 11. **Clients do not fail over in order, they use both.** Every resolver
on the network will send a share of its queries to each address, in whatever proportion it
feels like, and that is fine as long as both phones answer identically. It is also exactly
why the configuration is copied rather than recreated: two nodes with different blocklists
give you ads and broken sites roughly half the time, on a schedule nobody can reproduce.
That failure mode costs more evenings than the outage it was meant to prevent.

**Blocklists stay in sync on their own, configuration does not.** Each node downloads the
HaGeZi lists straight from the source on its own timer, so rule updates need nothing from
you. Anything you click in the primary's interface, though — a new list, an upstream, a
rewrite, an exception for a false positive — lives only there until you repeat the copy
above. Three `scp` runs a year is less machinery to maintain than a sync daemon, so the drift
check is a loop rather than a service. Run it from the desktop after any change:

```sh
for d in doubleclick.net googleadservices.com graph.facebook.com cloudflare.com YOUR_BANK; do
  printf '%-26s %-16s %s\n' "$d" \
    "$(dig @PRIMARY_IP +short "$d" | tail -1)" \
    "$(dig @SECOND_PHONE_IP +short "$d" | tail -1)"
done
```

Any row where the two columns disagree is the configurations having diverged. Keep your own
critical domains in that list, not just ad servers: the answer you care about is the one
where the primary says a real address and the secondary says `0.0.0.0`.

Step 14 applies here too. This phone is plugged in permanently and will swell just as
happily as the other one.

**If the second phone has no port, you may have to write one.** That is a different size
of project, and [ports/samsung-j3xlte](ports/samsung-j3xlte) documents one end to end: a
Galaxy J3 2016 that needed its own aports, a WiFi driver restored from another vendor
tree, and four separate boot failures before it came up. Read it before deciding whether
your spare phone is worth the weekend.

Once the node is reachable, [scripts/second-node.sh](scripts/second-node.sh) installs all
three jobs in one run.

**Why this is not a cluster.** A k3s agent wants around half of the 1.5 GB this phone has,
to schedule containers that the main phone already runs with RAM to spare, and every node to
node hop would cross the J3's 2.4 GHz radio while the S10+ has 5 GHz. You would pay
orchestration overhead for negative capacity. Old phones are worth adding as second copies
of small, stateless services — DNS, and little else — not as a compute pool.

## Optional: route the phone's internet over USB

Step 6 shared the desktop's connection as throwaway scaffolding. Made permanent, the cable
carries the phone's traffic and leaves the WiFi radio doing one job. WiFi stays configured
as in Steps 7–8: it remains the address your clients resolve against and the automatic
fallback when the cable or the desktop goes away.

**Do not expect this to speed up DNS.** Measured on this build, resolver latency was
identical either way — median 20 ms, p90 32 ms on WiFi against 20 ms and 27 ms over the
cable. `ping` does drop from 10 ms to 5 ms, which is what makes the idea look attractive,
but a DNS query spends its time reaching the upstream resolver, not crossing the last hop.
What the cable genuinely buys you is bulk throughput for Samba and backups, and airtime
handed back to every other client in the house.

> **Do not do this with a second phone plugged into the same desktop.** Every postmarketOS
> device brings its USB interface up as `172.16.42.1`, so two phones on two USB ports are
> two hosts answering to one address, on two interfaces sharing one `/24`. Outbound packets
> still leave the right phone, but the desktop delivers the *replies* to whichever interface
> wins the route lookup — often the wrong one. TCP dies with `connection reset by peer`
> while ICMP keeps working, so `ping` says the link is perfect while every encrypted DNS
> upstream fails. On this build it cost a day of "the network is slow sometimes": the
> resolver timed out on 21 of 25 uncached queries over USB and 0 of 25 over WiFi, same
> AdGuard configuration. Check with `ip neigh | grep 172.16.42.1` — two lines with
> different MACs means you have it.
>
> On this desktop the first culprit was a per-host route pinned in the second phone's
> NetworkManager profile, capturing `172.16.42.1` for the wrong interface:
>
> ```sh
> nmcli -f ipv4.routes connection show j3usb      # { ip = 172.16.42.1/32 }
> nmcli connection modify j3usb -ipv4.routes "172.16.42.1/32"
> ```
>
> **Removing it is not enough, and believing otherwise is how this bites you twice.** With
> the pinned route gone the address follows the lower-metric `/24`, which looks fixed —
> until something reboots. NetworkManager hands out route metrics in order of activation,
> so the phone that comes back last gets the *higher* metric and loses the address. Rebooting
> the server was enough to flip 102/103 into 104/103 and hand `172.16.42.1` back to the wrong
> phone, with 9 of 15 DNS queries timing out again. Two profiles sharing one subnet is the
> actual defect; route order was never yours to rely on.
>
> Pin the metric on the phone that must own the subnet, and stop the other profile from
> coming up on its own:
>
> ```sh
> nmcli connection modify pmos ipv4.route-metric 90
> nmcli connection modify j3usb connection.autoconnect no
> nmcli connection down j3usb
> ```
>
> That leaves exactly one route to `172.16.42.0/24` and no ARP ambiguity, verified across two
> reboots. The second phone keeps its profile for rescue work — `nmcli connection up j3usb`
> when its WiFi is what broke — and reaches everything else over WiFi meanwhile. Administer
> by the WiFi addresses regardless: they are never ambiguous.

On the phone, add a second default route with a better metric than the DHCP one. Write it
to a file rather than a `printf` one-liner, because the health check below is worth reading:

```sh
sudo tee /etc/local.d/usb-inet.start >/dev/null <<'EOF'
#!/bin/sh
# Default route over USB; wlan0 (metric ~319) stays as the automatic fallback.
# The check is a TCP connect, not a ping: a duplicate 172.16.42.1 passes ICMP
# happily while resetting every TCP connection, so a ping-based check installs
# exactly the broken route that takes DNS down. No TCP, no route, stay on WiFi.
(
  for i in $(seq 30); do
    ip route add default via 172.16.42.2 metric 100 2>/dev/null || { sleep 2; continue; }
    nc -w 3 -z 9.9.9.9 853 && break
    ip route del default via 172.16.42.2
    sleep 2
  done
) &
EOF
sudo chmod 755 /etc/local.d/usb-inet.start
sudo sh /etc/local.d/usb-inet.start
```

Verify both halves, not just the one that works. Delete the route and run the script: it
should come back. Then point the check at an unreachable address (`192.0.2.1`, reserved for
documentation) and run it again: the route must stay *absent*. A guard nobody tested is a
guard you do not have.

The retry loop covers the boot window where `ncm0` is not configured yet. The route wins
over `wlan0` while the USB link is up and disappears with it, so losing the desktop means
slower internet, not no internet. DNS replies to the LAN keep leaving through `wlan0`
either way: the local subnet is a connected route, which always beats a default route.

On the desktop, Step 6's iptables commands do not survive a reboot. Persist forwarding and
NAT through whatever actually owns your firewall — on this desktop that is ufw:

```sh
sudo ufw route allow from 172.16.42.0/24
sudo ufw route allow to 172.16.42.0/24
```

plus a masquerade block at the *top* of `/etc/ufw/before.rules` (before the `*filter`
section), then `sudo ufw reload`:

```
*nat
:POSTROUTING ACCEPT [0:0]
-A POSTROUTING -s 172.16.42.0/24 -o enp5s0 -j MASQUERADE
COMMIT
```

**The trap that looks like a dead DNS server.** ufw forwards ICMP out of the box and
rejects everything else, so `ping 9.9.9.9` from the phone works while every forwarded TCP
and UDP packet silently dies. AdGuard's encrypted upstreams then time out, queries hang,
and the whole network loses name resolution — with the phone still pinging the world
happily. Two lessons paid for in downtime: `systemctl is-active nftables firewalld` saying
`inactive` proves nothing, because ufw programs the kernel through iptables-nft; and a
forwarding test is only a test if it uses TCP or UDP, e.g. `nc -w 3 -z 9.9.9.9 853`. When
in doubt, `nft list ruleset` as root shows who is really dropping packets.

Roll the route out the way Step 16 teaches: apply, watch DNS from another machine, and be
ready to `ip route del default via 172.16.42.2` — that single command restores the WiFi
path instantly.

## Notes

**A load average around 11 with an idle CPU is normal here.** On Samsung downstream
kernels, TrustZone threads (`tz_worker_thread`, `tz_iwsock`, `ree_time`) sit in `D` state
forever, waiting on a secure world postmarketOS never initializes. `D` state counts toward
load without consuming CPU. Confirm with `top` (idle percentage) and thermal zones (cool)
before chasing it.

**Diagnose before reflashing.** The single most expensive mistake in this build was six
reflashes based on a theory, when `/proc/last_kmsg` and `/proc/cmdline` held the answer the
whole time. Opening visibility is always cheaper than another flash cycle.

**Back up before you trust it.** Phone storage is soldered: when it fails, it takes
everything with it. Step 15 covers this, and the part people skip is testing the restore.

## Layout

```
docs/
  technical-plan.md     mainline vs downstream analysis, topology, phases
  boot-recovery.md      bootloop diagnosis and flashing techniques
ports/
  samsung-j3xlte/       unofficial postmarketOS port for a second phone (SM-J320M)
scripts/
  wifi-setup.sh         connects the device to WiFi (passphrase hashed locally)
  second-node.sh        sets a second phone up as watchdog, VPN door and backup DNS
  recovery/             scripts for catching connectivity windows on an unstable device
    inject-key.sh       installs your SSH key, fixing StrictModes permissions
    probe.sh            dumps privilege, partition and hung-task state
    stabilize.sh        disables the panic via passwordless sudo, if available
    fix.sh              writes the permanent sysctl.d fix
```

Every script reads its target from environment variables, so nothing is hardcoded:

```sh
PHONE_HOST=172.16.42.1 PHONE_USER=user PHONE_KEY=~/.ssh/homelab ./scripts/recovery/probe.sh
```


Network addresses throughout are examples. Substitute your own.

## License

MIT. See [LICENSE](LICENSE).
