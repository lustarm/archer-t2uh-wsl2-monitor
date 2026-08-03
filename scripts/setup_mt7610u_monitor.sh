#!/usr/bin/env bash
#
# setup_mt7610u_monitor.sh
# Builds the in-tree mt76x0u driver for a TP-Link Archer T2UH (MediaTek MT7610U)
# against the *running* WSL2 kernel, loads it, and puts the adapter in monitor mode.
#
# Run as your normal user (NOT with sudo). It will call sudo itself where needed:
#     ./setup_mt7610u_monitor.sh
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
KVER="$(uname -r)"                       # e.g. 6.18.33.2-microsoft-standard-WSL2
KVER_NUM="${KVER%-microsoft*}"           # e.g. 6.18.33.2
TAG="linux-msft-wsl-${KVER_NUM}"         # matching WSL2-Linux-Kernel git tag
SRC_DIR="${SRC_DIR:-${HOME}/WSL2-Linux-Kernel}"
MT76_PATH="drivers/net/wireless/mediatek/mt76"
CHANNEL="${CHANNEL:-}"                    # optional: CHANNEL=6 ./script.sh
REGDOMAIN="${REGDOMAIN:-US}"

# The generated kernel release string must come out byte-identical to `uname -r`,
# or the modules get vermagic the running kernel rejects and modules_install
# targets a /lib/modules directory that doesn't exist.
#
# scripts/setlocalversion appends a '+' unless the tree sits on a tag it treats
# as a clean release -- and it does not recognize 'linux-msft-wsl-<ver>'. Its
# escape hatch: if the LOCALVERSION variable is set at all (even to empty), the
# '+' is skipped.
#
# Which one you want depends on the kernel actually booted:
#   * stock Microsoft kernel -> release has NO '+' -> pass LOCALVERSION=
#   * your own built kernel  -> release HAS   '+'  -> pass nothing
# Getting this backwards is the most common way to end up with modules that
# won't load, so derive it from uname -r rather than hardcoding it.
if [ "${KVER%+}" != "${KVER}" ]; then
    LV=()                                 # running a self-built '+' kernel
else
    LV=(LOCALVERSION=)                    # running the stock WSL2 kernel
fi

log()  { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] && die "Run as your normal user, not root/sudo. The script uses sudo itself."

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------
log "Kernel: ${KVER}  |  kernel-source tag: ${TAG}"
[ "${#LV[@]}" -eq 0 ] && warn "Self-built kernel detected ('+' in release): building WITHOUT LOCALVERSION=."

# A self-built kernel booted via .wslconfig 'kernel=' has no /lib/modules entry
# until you install one. That breaks USB passthrough itself: vhci_hcd is a module
# (CONFIG_USBIP_VHCI_HCD=m), so 'usbipd attach' prints "Loading vhci_hcd module"
# and then silently does nothing -- the adapter never shows up in lsusb.
if [ ! -d "/lib/modules/${KVER}" ]; then
    warn "/lib/modules/${KVER} does not exist -- the running kernel has NO modules installed."
    warn "Nothing can be modprobe'd, including vhci_hcd (USB/IP). Fix with a full install:"
    warn "    cd ${SRC_DIR} && make -j\$(nproc) && sudo make modules_install && sudo depmod -a"
    die  "Install the running kernel's modules first, then re-attach the adapter and re-run."
fi

log "Checking the adapter is attached (usbipd)..."
if ! lsusb | grep -qiE "148f:761a|MT7610|Archer T2"; then
    warn "MT7610U not found in lsusb. Make sure it's attached via 'usbipd attach' on Windows."
    lsmod | grep -q vhci_hcd \
        || warn "vhci_hcd is not loaded either -- try 'sudo modprobe vhci_hcd', then re-attach."
    lsusb || true
    die "Adapter not visible in this WSL session."
fi
lsusb | grep -iE "148f:761a|MT7610|Archer T2" || true

# ---------------------------------------------------------------------------
# Step 1: build dependencies + firmware
# ---------------------------------------------------------------------------
log "Installing build dependencies and firmware (sudo apt)..."
sudo apt-get update
sudo apt-get install -y build-essential flex bison libssl-dev libelf-dev bc \
                        dwarves linux-firmware wireless-regdb iw zstd

# ---------------------------------------------------------------------------
# Step 2: fetch matching kernel source
# ---------------------------------------------------------------------------
if [ ! -d "${SRC_DIR}/.git" ]; then
    log "Cloning WSL2 kernel source (${TAG})..."
    git clone --depth 1 --branch "${TAG}" \
        https://github.com/microsoft/WSL2-Linux-Kernel.git "${SRC_DIR}"
else
    log "Kernel source already present at ${SRC_DIR} (skipping clone)."
fi
cd "${SRC_DIR}"

# ---------------------------------------------------------------------------
# Step 3: configure + build
# ---------------------------------------------------------------------------
log "Seeding .config from the running kernel (/proc/config.gz)..."
zcat /proc/config.gz > .config

# Enable CONFIG_MT76x0U. NOTE: we edit .config directly instead of using
# ./scripts/config --module, because that helper upper-cases the symbol name
# and this symbol has a lowercase 'x' (MT76x0U) -- so the helper silently
# no-ops. MT76x0U has a menu prompt and 'select's the rest of the mt76 stack
# (mt76-core/usb, mt76x02-lib/usb, mt76x0-common), which olddefconfig pulls in.
#
# The re-seed above also means this has to be re-applied on every run: if you
# boot a self-built kernel whose own config lacked MT76x0U, /proc/config.gz
# hands back '# CONFIG_MT76x0U is not set' and silently undoes the last run.
log "Enabling CONFIG_MT76x0U (and its selected deps)..."
if grep -q '^# CONFIG_MT76x0U is not set$' .config; then
    sed -i 's/^# CONFIG_MT76x0U is not set$/CONFIG_MT76x0U=m/' .config
elif ! grep -q '^CONFIG_MT76x0U=' .config; then
    echo 'CONFIG_MT76x0U=m' >> .config
fi

make "${LV[@]}" olddefconfig

# Sanity-check the whole stack actually enabled before the long build.
grep -q '^CONFIG_MT76x0U=m$' .config \
    || die "CONFIG_MT76x0U did not enable -- check MAC80211/USB deps in .config"

# olddefconfig writes .config, but the build reads include/config/auto.conf.
# Until a build step syncs the two, an 'M=' build of the mt76 subdir sees an
# empty obj-m: it prints only "MODPOST Module.symvers", builds nothing, and
# exits 0. modules_prepare forces the sync (and generates kernel.release).
log "Syncing generated config (auto.conf) and preparing the tree..."
make "${LV[@]}" modules_prepare
grep -q '^CONFIG_MT76x0U=m$' include/config/auto.conf \
    || die "auto.conf still lacks CONFIG_MT76x0U -- the tree did not pick up the .config change."

# Verify the release string now, before spending 30 minutes on the build.
BUILT_RELEASE="$(cat include/config/kernel.release)"
[ "${BUILT_RELEASE}" = "${KVER}" ] \
    || die "kernel.release is '${BUILT_RELEASE}' but the running kernel is '${KVER}'. LOCALVERSION handling is wrong."

log "Full kernel build (needed for matching symbol CRCs; this takes a while)..."
make -j"$(nproc)" "${LV[@]}"

log "Building the mt76 modules..."
make -j"$(nproc)" "${LV[@]}" M="${MT76_PATH}" modules

# Confirm the module was actually produced -- a no-op build also exits 0.
BUILT_KO="${MT76_PATH}/mt76x0/mt76x0u.ko"
[ -f "${BUILT_KO}" ] || die "${BUILT_KO} was not built. Check CONFIG_MT76x0U in include/config/auto.conf."

# ...and that its vermagic matches the running kernel before installing.
BUILT_VERMAGIC="$(modinfo "${BUILT_KO}" 2>/dev/null | awk '/^vermagic:/ {print $2}')"
[ "${BUILT_VERMAGIC}" = "${KVER}" ] \
    || die "vermagic mismatch: built '${BUILT_VERMAGIC}' vs running '${KVER}'. Aborting install."

log "Installing mt76 modules into /lib/modules/${KVER}/ ..."
sudo make "${LV[@]}" M="${MT76_PATH}" modules_install
sudo depmod -a

# ---------------------------------------------------------------------------
# Step 3b: firmware
# ---------------------------------------------------------------------------
# Current linux-firmware ships mt7610u.bin.zst. The kernel can load that
# directly only with CONFIG_FW_LOADER_COMPRESS_ZSTD=y -- WSL2 kernels typically
# enable only ..._XZ, so the driver fails with "Direct firmware load ... failed"
# and no wlanX interface appears.
FW_DIR="/lib/firmware/mediatek"
if [ ! -f "${FW_DIR}/mt7610u.bin" ] && [ -f "${FW_DIR}/mt7610u.bin.zst" ]; then
    if grep -q '^CONFIG_FW_LOADER_COMPRESS_ZSTD=y' .config; then
        log "Firmware is zstd-compressed and the kernel supports zstd -- leaving as is."
    else
        log "Decompressing mt7610u.bin.zst (kernel lacks CONFIG_FW_LOADER_COMPRESS_ZSTD)..."
        sudo zstd -d -f "${FW_DIR}/mt7610u.bin.zst" -o "${FW_DIR}/mt7610u.bin"
    fi
fi

# ---------------------------------------------------------------------------
# Step 4: load the driver
# ---------------------------------------------------------------------------
log "Loading mt76x0u..."
if ! sudo modprobe mt76x0u 2>/tmp/modprobe_mt76.err; then
    warn "modprobe failed:"
    cat /tmp/modprobe_mt76.err
    if grep -qi "disagrees about version of symbol" /tmp/modprobe_mt76.err; then
        warn "Symbol CRC mismatch. Installing all freshly-built modules for consistency..."
        sudo make "${LV[@]}" modules_install
        sudo depmod -a
        sudo modprobe mt76x0u || die "Still failed to load mt76x0u. See dmesg."
    else
        die "Could not load mt76x0u. Check: dmesg | tail -30"
    fi
fi

log "Recent kernel messages:"
sudo dmesg | tail -20 || true

# ---------------------------------------------------------------------------
# Step 5: find the wireless interface
# ---------------------------------------------------------------------------
# Note: the interface is usually NOT wlan0 -- predictable naming renames it to
# wlx<mac> ("renamed from wlan0" in dmesg), so always discover it dynamically.
log "Locating the wireless interface..."
sleep 2
WIFI_IF="$(iw dev | awk '/Interface/ {print $2; exit}')"
[ -n "${WIFI_IF}" ] || die "No wireless interface appeared. Check 'dmesg | tail -30' (firmware load?)."
log "Wireless interface: ${WIFI_IF}"

# ---------------------------------------------------------------------------
# Step 6: monitor mode
# ---------------------------------------------------------------------------
log "Setting regulatory domain to ${REGDOMAIN}..."
sudo iw reg set "${REGDOMAIN}" || true
if iw reg get | grep -q '^country 00:'; then
    warn "Regulatory domain is still the world domain (country 00)."
    warn "If dmesg shows 'failed to load regulatory.db', cfg80211 asked for it before"
    warn "linux-firmware/wireless-regdb was installed. Reload it and set the domain again:"
    warn "    sudo modprobe -r mt76x0u && sudo modprobe cfg80211 && sudo iw reg set ${REGDOMAIN}"
    warn "Until then 5 GHz channels stay passive-scan only."
fi

log "Killing interfering services (NetworkManager / wpa_supplicant)..."
if command -v airmon-ng >/dev/null 2>&1; then
    sudo airmon-ng check kill || true
else
    sudo pkill wpa_supplicant 2>/dev/null || true
fi

log "Switching ${WIFI_IF} to monitor mode..."
sudo ip link set "${WIFI_IF}" down
sudo iw dev "${WIFI_IF}" set type monitor
sudo ip link set "${WIFI_IF}" up

if [ -n "${CHANNEL}" ]; then
    log "Setting channel ${CHANNEL}..."
    sudo iw dev "${WIFI_IF}" set channel "${CHANNEL}" || warn "Could not set channel ${CHANNEL}."
fi

log "Done. Interface state:"
iw dev "${WIFI_IF}" info

cat <<EOF

Monitor mode is active on ${WIFI_IF}.
  Capture:      sudo airodump-ng ${WIFI_IF}
  Set channel:  sudo iw dev ${WIFI_IF} set channel <n>
  Back to managed:
      sudo ip link set ${WIFI_IF} down
      sudo iw dev ${WIFI_IF} set type managed
      sudo ip link set ${WIFI_IF} up

Note: monitor mode / injection over USB-IP in WSL2 can be flaky (dropped frames).
EOF
