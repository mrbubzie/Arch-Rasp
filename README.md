# Arch Linux ARM Raspberry Pi 5 — GitHub Actions builder

Builds a writable AArch64 SD image entirely on GitHub's native ARM64 runner. No local Docker installation is required. This assembles an image using upstream binary packages; it does not compile the kernel from source.

## Build

1. Create a GitHub repository and upload all files, including `.github/workflows/build.yml` (hidden directories must be included).
2. Open Actions → Build Arch Linux ARM Raspberry Pi 5 (Btrfs) → Run workflow.
3. Choose 8 GiB (default) or 16 GiB. The unsafe 4 GiB option has been removed. Leave the mirror URL blank for the default HTTPS mirrors.
4. Download the `archlinuxarm-rpi5-aarch64-btrfs` artifact after success. Extract the artifact ZIP and decompress the `.img.gz` if your flashing tool requires it.

The artifact contains the compressed image and SHA-256 checksums for both raw and compressed images. Verify the compressed image with `sha256sum -c archlinuxarm-rpi5-aarch64.img.gz.sha256` on Linux or `shasum -a 256 -c archlinuxarm-rpi5-aarch64.img.gz.sha256` on macOS.

## Image contents

- Arch Linux ARM AArch64, CLI only, systemd
- linux-rpi, firmware-raspberrypi, raspberrypi-bootloader, Broadcom firmware
- NetworkManager, wpa_supplicant, wireless-regdb, iw, btrfs-progs
- MBR, 512 MiB FAT32 boot partition, Btrfs root (single top-level filesystem, no separate home or subvolumes; zstd:3 compression for new writes)
- No desktop, automatic login or automatic partition expansion added by this kit

Flash with Raspberry Pi Imager using a custom image. Flashing erases the selected card. Default upstream credentials are commonly alarm/alarm and root/root; change them immediately. Connect using `nmcli --ask device wifi connect 'YOUR_SSID'`.

## Limitations

The workflow uses privileged Docker on an ephemeral hosted runner. Runner availability, disk space, artifact storage quotas and billing depend on your GitHub account. The upstream rootfs is fetched over HTTPS and checked for archive readability, not independently authenticated by a pinned digest. Pacman package signing remains enabled. The build has not been executed on GitHub or boot-tested for this revision. PocketTerm35-specific display overlays are not added. The original v8 firmware configuration is retained; root boot arguments and initramfs are updated for Btrfs.

## Expanding the root filesystem

After enlarging partition 2 to fill the card (verify the device with `lsblk` first), run `sudo btrfs filesystem resize max /`. Do not use resize2fs on Btrfs. No automatic expansion is configured.

## Image validation

The assembler rejects filesystem images that exceed or differ from their partition size, verifies the final image length and compares partition contents byte-for-byte. GitHub Actions checks both actual partitions through read-only loop devices, verifies Btrfs data checksums and test-mounts both filesystems before publishing. If the root filesystem does not fit, select 16 GiB.
