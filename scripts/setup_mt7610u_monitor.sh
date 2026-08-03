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
SRC_DIR="${HOME}/WSL2-Linux-Kernel"
MT76_PATH="drivers/net/wireless/mediatek/mt76"
CHANNEL="${CHANNEL:-}"                    # optional: CHANNEL=6 ./script.sh
REGDOMAIN="${REGDOMAIN:-US}"

log()  { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] && die "Run as your normal user, not root/sudo. The script uses sudo itself."

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------
log "Kernel: ${KVER}  |  kernel-source tag: ${TAG}"

log "Checking the adapter is attached (usbipd)..."
if ! lsusb | grep -qiE "148f:761a|MT7610|Archer T2"; then
    warn "MT7610U not found in lsusb. Make sure it's attached via 'usbipd attach' on Windows."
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
                        dwarves linux-firmware iw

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
log "Enabling CONFIG_MT76x0U (and its selected deps)..."
if grep -q '^# CONFIG_MT76x0U is not set$' .config; then
    sed -i 's/^# CONFIG_MT76x0U is not set$/CONFIG_MT76x0U=m/' .config
elif ! grep -q '^CONFIG_MT76x0U=' .config; then
    echo 'CONFIG_MT76x0U=m' >> .config
fi

# LOCALVERSION= is REQUIRED on every make invocation below. The WSL2 kernel is
# tagged 'linux-msft-wsl-<ver>', which scripts/setlocalversion does not
# recognize as a clean release tag, so it appends '+' to the kernel release
# (e.g. ...WSL2+). That would (a) install modules into a nonexistent
# /lib/modules/...WSL2+/ dir and (b) give them vermagic that the running
# kernel rejects. Passing LOCALVERSION= (empty) suppresses the '+'.
make LOCALVERSION= olddefconfig

# Sanity-check the whole stack actually enabled before the long build.
grep -q '^CONFIG_MT76x0U=m$' .config \
    || die "CONFIG_MT76x0U did not enable -- check MAC80211/USB deps in .config"

log "Full kernel build (needed for matching symbol CRCs; this takes a while)..."
make -j"$(nproc)" LOCALVERSION=

log "Building the mt76 modules..."
make -j"$(nproc)" LOCALVERSION= M="${MT76_PATH}" modules

# Confirm the built module's vermagic matches the running kernel before install.
BUILT_KO="${MT76_PATH}/mt76x0/mt76x0u.ko"
BUILT_VERMAGIC="$(modinfo "${BUILT_KO}" 2>/dev/null | awk '/^vermagic:/ {print $2}')"
[ "${BUILT_VERMAGIC}" = "${KVER}" ] \
    || die "vermagic mismatch: built '${BUILT_VERMAGIC}' vs running '${KVER}'. Aborting install."

log "Installing mt76 modules into /lib/modules/${KVER}/ ..."
sudo make LOCALVERSION= M="${MT76_PATH}" modules_install
sudo depmod -a

# ---------------------------------------------------------------------------
# Step 4: load the driver
# ---------------------------------------------------------------------------
log "Loading mt76x0u..."
if ! sudo modprobe mt76x0u 2>/tmp/modprobe_mt76.err; then
    warn "modprobe failed:"
    cat /tmp/modprobe_mt76.err
    if grep -qi "disagrees about version of symbol" /tmp/modprobe_mt76.err; then
        warn "Symbol CRC mismatch. Installing all freshly-built modules for consistency..."
        sudo make LOCALVERSION= modules_install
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

\033[1;32mMonitor mode is active on ${WIFI_IF}.\033[0m
  Capture:      sudo airodump-ng ${WIFI_IF}
  Set channel:  sudo iw dev ${WIFI_IF} set channel <n>
  Back to managed:
      sudo ip link set ${WIFI_IF} down
      sudo iw dev ${WIFI_IF} set type managed
      sudo ip link set ${WIFI_IF} up

Note: monitor mode / injection over USB-IP in WSL2 can be flaky (dropped frames).
EOF
