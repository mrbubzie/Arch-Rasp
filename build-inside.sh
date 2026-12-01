#!/bin/bash
set -euo pipefail
cd /work
mkdir -p cache output
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
mkdir -p "$ROOT"
ROOTFS=cache/ArchLinuxARM-rpi-aarch64-latest.tar.gz
DEFAULT_MIRRORS=(
  "https://ca.us.mirror.archlinuxarm.org/os/ArchLinuxARM-rpi-aarch64-latest.tar.gz"
  "https://jp.mirror.archlinuxarm.org/os/ArchLinuxARM-rpi-aarch64-latest.tar.gz"
)
if [ -n "${ROOTFS_URL:-}" ]; then DEFAULT_MIRRORS=("$ROOTFS_URL"); fi
if [ -s "$ROOTFS" ] && ! bsdtar -tf "$ROOTFS" >/dev/null 2>&1; then
  echo 'Cached rootfs archive is invalid; removing it.' >&2
  rm -f "$ROOTFS"
fi
if [ ! -s "$ROOTFS" ]; then
  downloaded=0
  for url in "${DEFAULT_MIRRORS[@]}"; do
    echo "Downloading root filesystem from: $url"
    rm -f "$ROOTFS.part"
    if curl --fail --location --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 1200 --proto '=https' --tlsv1.2 "$url" -o "$ROOTFS.part" && bsdtar -tf "$ROOTFS.part" >/dev/null 2>&1; then
      mv "$ROOTFS.part" "$ROOTFS"
      downloaded=1
      break
    fi
    echo "Mirror failed or returned invalid archive: $url" >&2
  done
  if [ "$downloaded" -ne 1 ]; then
    rm -f "$ROOTFS.part"
    echo 'ERROR: Could not download a valid Arch Linux ARM rootfs from any configured HTTPS mirror.' >&2
    exit 1
  fi
fi
echo '[1/6] Extracting Arch Linux ARM rootfs'
bsdtar -xpf "$ROOTFS" -C "$ROOT"
# Run ARM64 pacman from the ARM64 rootfs on the native ARM64 runner.
# The disposable privileged container provides chroot mounts.
# Arch rootfs may ship /etc/resolv.conf as a dangling symlink.
# Save its exact original form and use a temporary real file for package downloads.
ORIGINAL_RESOLV_LINK=""
if [ -L "$ROOT/etc/resolv.conf" ]; then
  ORIGINAL_RESOLV_LINK=$(readlink "$ROOT/etc/resolv.conf")
fi
rm -f "$ROOT/etc/resolv.conf"
cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf"
mkdir -p "$ROOT/var/cache/pacman/pkg" "$ROOT/run" "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
# Create only essential device nodes in the staging root. Docker may forbid mknod;
# pacman can use /dev/null from a minimal bind mount instead.
mount --bind /dev "$ROOT/dev"
mount -t proc proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"
cleanup_mounts() { umount -l "$ROOT/sys" 2>/dev/null || :; umount -l "$ROOT/proc" 2>/dev/null || :; umount -l "$ROOT/dev" 2>/dev/null || :; }
trap 'cleanup_mounts; rm -rf "$TMP"' EXIT
# Avoid chroot-only autodetect errors: generate a generic initramfs for Pi 5.
# The root device is not visible from inside Docker during package hooks.
if grep -q '^HOOKS=' "$ROOT/etc/mkinitcpio.conf"; then
  sed -i -E '/^HOOKS=/s/\<autodetect\> *//g; /^HOOKS=/s/\<microcode\> *//g' "$ROOT/etc/mkinitcpio.conf"
fi
printf '\n[2/6] Initializing Arch Linux ARM package signing keys\n' 
chroot "$ROOT" /usr/bin/pacman-key --init
chroot "$ROOT" /usr/bin/pacman-key --populate archlinuxarm
printf '\n[3/6] Installing Pi 5 kernel, firmware, Wi-Fi and NetworkManager\n'
# Replace conflicting generic kernel / legacy U-Boot if present.
for pkg in linux-aarch64 uboot-raspberrypi; do
  if chroot "$ROOT" /usr/bin/pacman -Qq "$pkg" >/dev/null 2>&1; then
    chroot "$ROOT" /usr/bin/pacman -Rdd --noconfirm "$pkg"
  fi
done
# Pacman's CheckSpace cannot resolve the temporary chroot cache mountpoint
# under Docker overlayfs, producing a false "not enough free disk space".
# Disable only that check in the disposable staging root, after checking the
# actual backing filesystem capacity. Package signatures remain enforced.
free_kib=$(df -Pk "$ROOT" | awk 'NR==2 {print $4}')
if [ -z "$free_kib" ] || [ "$free_kib" -lt 8388608 ]; then
  echo "ERROR: Builder needs at least 8 GiB free; available: ${free_kib:-unknown} KiB" >&2
  echo 'Use a runner with more free disk space.' >&2
  exit 1
fi
if grep -Eq '^[[:space:]]*CheckSpace([[:space:]]|$)' "$ROOT/etc/pacman.conf"; then
  sed -i -E 's/^([[:space:]]*)CheckSpace([[:space:]]*)$/\1# CheckSpace disabled for temporary Docker chroot/' "$ROOT/etc/pacman.conf"
fi
chroot "$ROOT" /usr/bin/pacman -Syu --noconfirm --needed linux-rpi firmware-raspberrypi raspberrypi-bootloader linux-firmware-broadcom networkmanager wpa_supplicant wireless-regdb iw btrfs-progs
# Verify actual installed packages, rather than copying unregistered files.
for pkg in linux-rpi firmware-raspberrypi raspberrypi-bootloader linux-firmware-broadcom networkmanager wpa_supplicant wireless-regdb iw btrfs-progs; do
  chroot "$ROOT" /usr/bin/pacman -Q "$pkg" >/dev/null || { echo "Missing $pkg" >&2; exit 1; }
done
# Restore runtime DNS management in the final image rather than baking in Docker DNS.
rm -f "$ROOT/etc/resolv.conf"
if [ -n "$ORIGINAL_RESOLV_LINK" ]; then
  ln -s "$ORIGINAL_RESOLV_LINK" "$ROOT/etc/resolv.conf"
else
  ln -s /run/NetworkManager/resolv.conf "$ROOT/etc/resolv.conf"
fi
printf '\n[4/6] Configuring boot, Wi-Fi, NetworkManager and first boot\n' 
find "$ROOT/boot" -name 'bcm2712-rpi-5-b.dtb' | grep -q . || { echo 'Pi 5 DTB missing' >&2; exit 1; }
# Pi 5 normally uses kernel_2712.img; retain fallback for linux-rpi package variants.
KERNEL=''
for k in kernel_2712.img kernel8.img Image; do if [ -f "$ROOT/boot/$k" ]; then KERNEL=$k; break; fi; done
[ -n "$KERNEL" ] || { echo 'ARM64 boot kernel missing' >&2; exit 1; }
[ -d "$ROOT/boot/overlays" ] || { echo 'Raspberry Pi boot overlays missing' >&2; exit 1; }
# Make sure the firmware dependency and Wi-Fi firmware are actually installed.
chroot "$ROOT" /usr/bin/pacman -Q firmware-raspberrypi raspberrypi-bootloader linux-rpi >/dev/null
# Explicitly include Btrfs in the generic initramfs.
mkdir -p "$ROOT/etc/mkinitcpio.conf.d"
if find "$ROOT/usr/lib/modules" -name 'btrfs.ko*' | grep -q .; then
  printf 'MODULES+=(btrfs)\n' > "$ROOT/etc/mkinitcpio.conf.d/90-btrfs.conf"
fi
chroot "$ROOT" /usr/bin/mkinitcpio -P
chroot "$ROOT" /usr/bin/lsinitcpio /boot/initramfs-linux.img > "$TMP/initramfs-list"
grep -Eq '(^|/)btrfs\.ko([.]|$)' "$TMP/initramfs-list" || {
  # A built-in Btrfs driver needs no module in the initramfs.
  find "$ROOT/usr/lib/modules" -name modules.builtin -exec grep -l 'fs/btrfs/btrfs.ko' {} + | grep -q . || { echo 'Btrfs driver missing' >&2; exit 1; }
}
# Boot firmware must load the initramfs generated by the kernel package.
[ -s "$ROOT/boot/initramfs-linux.img" ] || { echo 'Pi 5 initramfs missing' >&2; exit 1; }
cat > "$ROOT/boot/config.txt" <<CONFIG
arm_64bit=1
kernel=$KERNEL
initramfs initramfs-linux.img followkernel
enable_uart=1
dtoverlay=vc4-kms-v3d
CONFIG
cat > "$ROOT/boot/cmdline.txt" <<'CMD'
console=serial0,115200 console=tty1 root=LABEL=ALARMROOT rootfstype=btrfs rootflags=compress=zstd:3 rootwait rw
CMD
cat > "$ROOT/etc/fstab" <<'FSTAB'
LABEL=ALARMROOT / btrfs defaults,noatime,compress=zstd:3 0 0
LABEL=ALARMBOOT /boot vfat defaults 0 2
FSTAB
printf 'archpi\n' > "$ROOT/etc/hostname"
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants" "$ROOT/etc/NetworkManager/conf.d"
ln -sfn /usr/lib/systemd/system/NetworkManager.service "$ROOT/etc/systemd/system/multi-user.target.wants/NetworkManager.service"
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/systemd-networkd.service"
# Avoid networkd competing with NetworkManager for interfaces.
ln -sfn /dev/null "$ROOT/etc/systemd/system/systemd-networkd.service"
cat > "$ROOT/etc/NetworkManager/conf.d/10-wifi.conf" <<'NM'
[device]
wifi.scan-rand-mac-address=no
NM
cat > "$ROOT/root/POST-BOOT.txt" <<'POST'
NetworkManager, the Raspberry Pi kernel/firmware, and Wi-Fi support were installed
in the image at build time. No Ethernet connection is required for Wi-Fi setup.
Connect to Wi-Fi using:
  nmcli radio wifi on
  nmcli device wifi list
  nmcli --ask device wifi connect 'YOUR_SSID'
Check status:
  nmcli device status
  ip -br addr
  dmesg | grep -i brcmfmac
Change default passwords immediately:
  passwd
  passwd alarm
NOTE: Wi-Fi connectivity still depends on correct Pi 5 firmware, hardware,
regulatory domain, and access-point settings. Image has not been Pi 5 boot-tested.
POST
chroot "$ROOT" /usr/bin/pacman -Scc --noconfirm
# Restore normal disk-space checks for the installed system.
sed -i "s/^\([[:space:]]*\)# CheckSpace disabled for temporary Docker chroot$/\1CheckSpace/" "$ROOT/etc/pacman.conf"
cleanup_mounts
# Stop any agent left behind by pacman-key; assembler also skips sockets.
chroot "$ROOT" /usr/bin/gpgconf --kill gpg-agent 2>/dev/null || true
trap 'rm -rf "$TMP"' EXIT
printf '\n[5/6] Assembling writable image\n'
python3 /usr/local/bin/assemble-image "$ROOT" output/archlinuxarm-rpi5-aarch64.img "${IMAGE_SIZE_GIB:-8}"
printf '\n[6/6] Writing checksum\n'
(cd output && sha256sum archlinuxarm-rpi5-aarch64.img > archlinuxarm-rpi5-aarch64.img.sha256)
echo 'SUCCESS: output/archlinuxarm-rpi5-aarch64.img'
