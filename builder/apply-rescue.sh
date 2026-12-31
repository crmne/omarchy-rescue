#!/bin/bash

# Layer Omarchy Rescue onto an omarchy-iso checkout: the rescue files, the
# extra packages, and the rescue boot entries. By default the stock installer
# stays exactly as it is, alongside rescue. With --rescue-only, its boot entries
# are dropped too, for the rescue-only ISO (builder/build-rescue-only.sh).
# Every edit is checked afterwards, so a change upstream that moves one of the
# anchors fails the build here instead of shipping an ISO with no rescue entry.
#
#   builder/apply-rescue.sh [--rescue-only] <omarchy-iso checkout>

set -euo pipefail

RESCUE_ONLY=
if [[ ${1:-} == --rescue-only ]]; then
  RESCUE_ONLY=1
  shift
fi

RESCUE_ROOT=$(realpath "${BASH_SOURCE[0]%/*}/..")
ISO=$(realpath "${1:?usage: apply-rescue.sh [--rescue-only] <omarchy-iso checkout>}")
CONFIGS=$ISO/configs

RESCUE_ARGS="omarchy.rescue=kms cow_spacesize=50%"
RESCUE_BASIC_ARGS="omarchy.rescue=tty cow_spacesize=50% nomodeset"

fail() {
  echo "apply-rescue: $*" >&2
  exit 1
}

expect() {
  local file=$1 pattern=$2
  grep -qF -- "$pattern" "$file" || fail "expected '$pattern' in ${file#"$ISO"/} after patching"
}

# Files and packages.
cp -a "$RESCUE_ROOT/configs/airootfs/." "$CONFIGS/airootfs/"
cp "$RESCUE_ROOT/configs/rescue.packages" "$CONFIGS/rescue.packages"
for mirror in stable rc edge; do
  cp "$CONFIGS/pacman-online-$mirror.conf" "$CONFIGS/airootfs/usr/share/omarchy-rescue/"
done

# Rescue packages join the live environment's package list, which also puts
# them in the offline mirror mkarchiso installs the live root from.
build=$ISO/builder/build-iso.sh
anchor='printf '"'"'%s\n'"'"' "${arch_packages[@]}" >> "$live_packages_file"'
expect "$build" "$anchor"
ANCHOR=$anchor awk '
  { print }
  $0 == ENVIRON["ANCHOR"] {
    print "grep -hv '"'"'^#\\|^$'"'"' /configs/rescue.packages >> \"$live_packages_file\""
    print "sort -u -o \"$live_packages_file\" \"$live_packages_file\""
  }
' "$build" >"$build.new"
mv "$build.new" "$build"
chmod +x "$build"
expect "$build" "/configs/rescue.packages"

# The stock installer drops iwd.service from live boot because it installs
# offline. Omarchy Rescue needs iwd running for Wi-Fi (impala).
iwd_drop='rm -rf "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/iwd.service"'
expect "$build" "$iwd_drop"
sed -i 's|^rm -rf "\$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/iwd.service"$|# kept for Omarchy Rescue Wi-Fi (impala)|' "$build"
expect "$build" "# kept for Omarchy Rescue Wi-Fi (impala)"

# The stock installer strips all Wi-Fi and Bluetooth radio firmware from the
# live root because it installs offline. Keep Wi-Fi firmware for Omarchy Rescue
# while still trimming Bluetooth, audio DSP, datacenter NIC, camera, and ARM
# SoC firmware.
customize=$CONFIGS/airootfs/root/customize_airootfs.sh
expect "$customize" 'rm -rf "$fw"/intel/iwlwifi'
expect "$customize" '"$fw"/dpaa2'
awk '
  /^  rm -rf "\$fw"\/intel\/iwlwifi/ {
    skipping = 1
    print "  rm -rf \"$fw\"/intel/ibt-* \"$fw\"/rtl_bt \"$fw\"/ar3k \\"
    print "    \"$fw\"/cirrus \"$fw\"/ti \"$fw\"/sdca \"$fw\"/intel/vpu \"$fw\"/intel/ish \"$fw\"/intel/qat \\"
    next
  }
  skipping && /"\$fw"\/dpaa2/ { skipping = 0 }
  !skipping { print }
' "$customize" >"$customize.new"
mv "$customize.new" "$customize"
chmod +x "$customize"
if grep -q 'iwlwifi' "$customize"; then
  fail "radio firmware trimming still removes iwlwifi in ${customize#"$ISO"/}"
fi
expect "$customize" '"$fw"/dpaa2'

# The installer wizard must not start in a rescue boot, even on the fallback
# console where tty1 autologs in the way it does for an install.
script=$CONFIGS/airootfs/root/.automated_script.sh
anchor='[[ $(tty) == /dev/tty1 || ${OMARCHY_KMSCON:-} == 1 ]] || exit 0'
expect "$script" "$anchor"
ANCHOR=$anchor awk '
  { print }
  $0 == ENVIRON["ANCHOR"] { print "grep -qw omarchy.rescue /proc/cmdline && exit 0" }
' "$script" >"$script.new"
mv "$script.new" "$script"
expect "$script" "grep -qw omarchy.rescue /proc/cmdline && exit 0"

# ISO identity and file modes.
profile=$CONFIGS/profiledef.sh
if [[ -n $RESCUE_ONLY ]]; then
  iso_name=omarchy-rescue
  iso_application="Omarchy Rescue"
else
  iso_name=omarchy-with-rescue
  iso_application="Omarchy Installer and Rescue"
fi
sed -i \
  -e "s/^iso_name=.*/iso_name=\"$iso_name\"/" \
  -e "s/^iso_application=.*/iso_application=\"$iso_application\"/" \
  "$profile"
{
  echo
  echo "# Omarchy Rescue"
  echo "file_permissions+=("
  for bin in "$RESCUE_ROOT"/configs/airootfs/usr/local/bin/*; do
    echo "  [\"/usr/local/bin/${bin##*/}\"]=\"0:0:755\""
  done
  echo ")"
} >>"$profile"
expect "$profile" "iso_name=\"$iso_name\""
expect "$profile" '["/usr/local/bin/omarchy-rescue"]="0:0:755"'

# GRUB (UEFI, and loopback for Ventoy-style boots): add two rescue entries,
# cloned from the stock Install entry so they boot the same kernel with the
# same arguments, make rescue the default, and show the menu. Rescue-only drops
# the installer's own entries.
add_grub_entries() {
  local cfg=$1
  expect "$cfg" 'menuentry "Install"'
  awk -v rescue="$RESCUE_ARGS" -v basic="$RESCUE_BASIC_ARGS" -v rescue_only="$RESCUE_ONLY" '
    function emit(title, id, args, drop_splash,   i, line) {
      for (i = 1; i <= n; i++) {
        line = block[i]
        if (i == 1) {
          sub(/menuentry "Install"/, "menuentry \"" title "\"", line)
          sub(/--id .archlinux./, "--id '"'"'" id "'"'"'", line)
        }
        if (line ~ /^[[:space:]]*linux /) {
          if (drop_splash) {
            gsub(/%BOOT_SPLASH_KERNEL_OPTIONS%/, "", line)
            gsub(/ quiet splash/, "", line)
          }
          line = line " " args
        }
        print line
      }
      print ""
    }
    /^menuentry "Install"/ && !done { collecting = 1 }
    collecting { block[++n] = $0 }
    !collecting { print }
    collecting && /^}/ {
      collecting = 0; done = 1
      emit("Omarchy Rescue", "omarchy-rescue", rescue, 0)
      emit("Omarchy Rescue, basic console", "omarchy-rescue-basic", basic, 1)
      if (!rescue_only) for (i = 1; i <= n; i++) print block[i]
    }
  ' "$cfg" >"$cfg.new"
  mv "$cfg.new" "$cfg"
  sed -i \
    -e 's/^default=archlinux$/default=omarchy-rescue/' \
    -e 's/^timeout=0$/timeout=10/' \
    -e 's/^timeout_style=hidden$/timeout_style=menu/' \
    "$cfg"
  expect "$cfg" "--id 'omarchy-rescue'"
  expect "$cfg" "--id 'omarchy-rescue-basic'"
  expect "$cfg" "$RESCUE_ARGS"
  expect "$cfg" "default=omarchy-rescue"
  expect "$cfg" "timeout=10"
  if [[ -n $RESCUE_ONLY ]] && grep -q -- "--id 'archlinux'" "$cfg"; then
    fail "installer entries left in ${cfg#"$ISO"/} for a rescue-only ISO"
  fi
}
add_grub_entries "$CONFIGS/grub/grub.cfg"
add_grub_entries "$CONFIGS/grub/loopback.cfg"

# Widen the GRUB theme's boot menu so "Omarchy Rescue, basic console" fits
# without clipping, and add a row when the Install entry stays alongside.
grub_theme=$CONFIGS/grub/themes/omarchy/theme.txt
if [[ -f $grub_theme ]]; then
  sed -i \
    -e 's/^    left = 50%-150$/    left = 50%-280/' \
    -e 's/^    width = 300$/    width = 560/' \
    "$grub_theme"
  if [[ -z $RESCUE_ONLY ]]; then
    sed -i 's/^    height = 84$/    height = 126/' "$grub_theme"
  fi
  expect "$grub_theme" "width = 560"
fi

# Syslinux (BIOS): the same two entries ahead of the installer (or alone, for
# rescue-only), rescue default.
syslinux=$CONFIGS/syslinux/archiso_sys-linux.cfg
append=$(awk '/^LABEL arch64$/ { found = 1 } found && /^APPEND / { sub(/^APPEND /, ""); print; exit }' "$syslinux")
[[ -n $append ]] || fail "no APPEND line for LABEL arch64 in ${syslinux#"$ISO"/}"
kernel_lines=$(awk '/^LABEL arch64$/ { found = 1 } found && /^(LINUX|INITRD) / { print } found && /^APPEND / { exit }' "$syslinux")
basic_append=$(sed -E 's/ (quiet|loglevel=[^ ]+|systemd\.show_status=[^ ]+|rd\.udev\.log_level=[^ ]+|vt\.global_cursor_default=[^ ]+)//g' <<<"$append")
{
  cat <<CFG
LABEL omarchyrescue
TEXT HELP
Boot Omarchy Rescue: a live console with rescue tools and AI agents.
ENDTEXT
MENU LABEL Omarchy ^Rescue (x86_64, BIOS)
$kernel_lines
APPEND $append $RESCUE_ARGS

LABEL omarchyrescuebasic
TEXT HELP
Boot Omarchy Rescue on the plain text console, for displays kmscon can't drive.
ENDTEXT
MENU LABEL Omarchy Rescue, ^basic console (x86_64, BIOS)
$kernel_lines
APPEND $basic_append $RESCUE_BASIC_ARGS

CFG
  [[ -n $RESCUE_ONLY ]] || cat "$syslinux"
} >"$syslinux.new"
mv "$syslinux.new" "$syslinux"
sed -i \
  -e 's/^DEFAULT arch64$/DEFAULT omarchyrescue/' \
  -e 's/^TIMEOUT 1$/TIMEOUT 100/' \
  "$CONFIGS/syslinux/archiso_sys.cfg"
expect "$syslinux" "LABEL omarchyrescuebasic"
expect "$CONFIGS/syslinux/archiso_sys.cfg" "DEFAULT omarchyrescue"

echo "Applied Omarchy Rescue to $ISO"
