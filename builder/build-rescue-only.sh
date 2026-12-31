#!/bin/bash

# Build the rescue-only ISO inside the Arch build container. It is the Omarchy
# ISO's live system with the rescue layer and without the installer: no offline
# package mirror, no root image, no configurator entries. The live root installs
# straight from the online repos of the chosen channel, which also keeps it
# under GitHub's 2GB release asset limit.
#
# Expects the same mounts as omarchy-iso's build-iso.sh: /archiso, /builder
# (omarchy-iso's builder), /configs (omarchy-iso's configs with the rescue
# layer applied), and /out.

set -euo pipefail

export OMARCHY_ARCH=x86_64
export OMARCHY_KERNEL="${OMARCHY_KERNEL:-linux-omarchy}"
OMARCHY_MIRROR="${OMARCHY_MIRROR:-stable}"
case $OMARCHY_MIRROR in
edge) OMARCHY_SETTINGS_PACKAGE=omarchy-settings-dev ;;
*) OMARCHY_SETTINGS_PACKAGE=omarchy-settings ;;
esac
online_conf=pacman-online-$OMARCHY_MIRROR.conf

# shellcheck source=/dev/null
source /builder/grub-platform.sh
# shellcheck source=/dev/null
source /builder/boot-menu-theme.sh

# Same container setup as build-iso.sh: a full upgrade so the tools match the
# mirror, and the Omarchy signing key trusted for the [omarchy] repo.
pacman-key --init
pacman --noconfirm -Sy archlinux-keyring
pacman --noconfirm -Syu archiso grub imagemagick python terminus-font
pacman-key --add /builder/omarchy.gpg
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571
pacman --config "/configs/$online_conf" --noconfirm -Sy omarchy-keyring
pacman-key --populate omarchy

profile=/var/cache/rescue-profile
rm -rf "$profile"
mkdir -p "$profile"

# Arch's releng profile, then Omarchy's additions on top, as build-iso.sh does.
cp -r /archiso/configs/releng/* "$profile/"
rm "$profile/airootfs/etc/motd"
rm -rf "$profile/airootfs/etc/systemd/system/multi-user.target.wants/reflector.service"
rm -rf "$profile/airootfs/etc/systemd/system/reflector.service.d"
rm -rf "$profile/airootfs/etc/xdg/reflector"
cp -r /configs/* "$profile/"
echo "$OMARCHY_MIRROR" >"$profile/airootfs/root/omarchy_mirror"

# Live kernel mkinitcpio preset: linux-omarchy alongside linux-t2, dropping
# releng's stock linux preset so mkinitcpio doesn't look for vmlinuz-linux.
# Compress both live initramfses with xz (smaller than zstd and avoids the
# kernel's 8 MiB zstd initramfs window limit at -19) and drop PXE/plymouth/try
# hooks unused by the rescue-only ISO.
cp "/builder/${OMARCHY_KERNEL}.preset" "$profile/airootfs/etc/mkinitcpio.d/${OMARCHY_KERNEL}.preset"
rm -f "$profile/airootfs/etc/mkinitcpio.d/linux.preset"
cat >"$profile/airootfs/etc/mkinitcpio.conf.d/archiso.conf" <<'EOF'
MODULES=(loop)
HOOKS=(base udev microcode modconf memdisk archiso archiso_loop_mnt block filesystems keyboard)
COMPRESSION="xz"
COMPRESSION_OPTIONS=(-T0)
EOF

# Resolve GRUB platform markers and kernel options the same way build-iso.sh does.
boot_splash_kernel_options="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0 disablehooks=plymouth plymouth.enable=0 "
kernel_options="xe.enable_panel_replay=0 initramfs_async=0 intel_idle.states_off=0x3fc"
for grub_config in "$profile/grub/grub.cfg" "$profile/grub/loopback.cfg"; do
  configure_grub_platform "$grub_config" "$OMARCHY_ARCH" ""
  sed -i \
    -e "s|%KERNEL%|$OMARCHY_KERNEL|g" \
    -e "s|%BOOT_SPLASH_KERNEL_OPTIONS%|$boot_splash_kernel_options|g" \
    -e "s|%KERNEL_OPTIONS%|$kernel_options|g" \
    "$grub_config"
done

# Build Omarchy's Tokyo Night GRUB theme and BIOS splash from omarchy-settings.
theme_pkg_dir=/tmp/rescue-theme-pkg
rm -rf "$theme_pkg_dir"
mkdir -p "$theme_pkg_dir"
pacman --config "/configs/$online_conf" --noconfirm --cachedir "$theme_pkg_dir" -Swdd "$OMARCHY_SETTINGS_PACKAGE"
settings_archive=$(find "$theme_pkg_dir" -maxdepth 1 -name "$OMARCHY_SETTINGS_PACKAGE-[0-9]*.pkg.tar.*" ! -name '*.sig' | head -n1)
[[ -n $settings_archive ]] || { echo "ERROR: could not download $OMARCHY_SETTINGS_PACKAGE for boot menu theme" >&2; exit 1; }
build_grub_theme "$profile/grub/themes/omarchy" "$settings_archive"
build_syslinux_splash "$profile/syslinux/splash.png" "$settings_archive"
rm -rf "$theme_pkg_dir"

# The live system's own packages: releng's, the x86_64 ones build-iso.sh adds
# for the live environment (read from it so the two can't drift), and the
# rescue set.
x86_arch_packages=$(awk '/^[[:space:]]*arch_packages=.*linux-t2/ { sub(/^[[:space:]]*/, ""); print; exit }' /builder/build-iso.sh)
[[ -n $x86_arch_packages ]] || { echo "ERROR: could not read x86_64 arch_packages from /builder/build-iso.sh" >&2; exit 1; }
eval "$x86_arch_packages"
{
  printf '%s\n' "${arch_packages[@]}"
  grep -hv '^#\|^$' /configs/rescue.packages
} >>"$profile/packages.x86_64"
# Drop stock linux (live ISO boots linux-omarchy or linux-t2), broadcom-wl
# (hard-depends on stock linux), releng's extra boot menu payloads, and
# installer/desktop/legacy releng packages unused in the rescue console so all
# 7 agents, both kernels, and Wi-Fi firmware fit under GitHub's 2 GiB limit.
rescue_excludes=(
  linux
  broadcom-wl
  memtest86+
  memtest86+-efi
  edk2-shell
  archinstall
  noto-fonts-cjk
  linux-firmware-marvell
  sof-firmware
  alsa-utils
  brltty
  espeakup
  livecd-sounds
  cloud-init
  man-db
  man-pages
  vim
  screen
  grml-zsh-config
  lynx
  irssi
  lftp
  mc
  darkhttpd
  open-vm-tools
  virtualbox-guest-utils-nox
  hyperv
  modemmanager
  wpa_supplicant
  wireless_tools
  wvdial
  pptpclient
  xl2tpd
  vpnc
  openconnect
  linux-atm
  openpgp-card-tools
  sequoia-sq
  pcsclite
  bolt
  refind
  plymouth
  nfs-utils
  open-iscsi
  nbd
  mkinitcpio-nfs-utils
  dnsmasq
  openvpn
  qemu-guest-agent
)
for excluded in "${rescue_excludes[@]}"; do
  sed -i "\\|^${excluded//+/[+]}$|d" "$profile/packages.x86_64"
done
sort -u -o "$profile/packages.x86_64" "$profile/packages.x86_64"

# Install from the online repos, and leave the live system pointed at them.
# There's no offline mirror, and mkarchiso refuses a permissions entry for a
# path that doesn't exist, so drop that one.
sed -i \
  -e "s/^pacman_conf=.*/pacman_conf=\"$online_conf\"/" \
  -e '\|"/var/cache/omarchy/mirror/offline/"|d' \
  "$profile/profiledef.sh"
# Rescue-only carries several large standalone agent binaries and must stay
# under GitHub Releases' 2 GiB asset limit; xz with the x86 BCJ filter shrinks
# those ELF binaries substantially compared to zstd.
printf '%s\n' "airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-b' '1M')" >>"$profile/profiledef.sh"
cp "$profile/$online_conf" "$profile/airootfs/etc/pacman.conf"

mkarchiso -v -w "$profile/work/" -o /out/ "$profile/"

if [[ -n ${HOST_UID:-} && -n ${HOST_GID:-} ]]; then
  chown -R "$HOST_UID:$HOST_GID" /out/
fi
