# Manual steps

The same procedure as `scripts/setup_mt7610u_monitor.sh`, broken out so you can run it by
hand and understand each part. Replace the kernel version/tag with whatever `uname -r`
reports on your machine.

## 0. Confirm the adapter is attached

```bash
lsusb | grep -i 148f:761a      # → Ralink/MediaTek MT7610U (Archer T2U)
```

If nothing shows, attach it from Windows first:

```powershell
usbipd list
usbipd attach --wsl --busid <BUSID>
```

## 1. Install build dependencies + firmware

```bash
sudo apt update
sudo apt install -y build-essential flex bison libssl-dev libelf-dev bc \
                    dwarves linux-firmware iw
```

`linux-firmware` provides `mt7610u.bin`, which the driver needs to initialize the chip.

## 2. Clone the matching kernel source

```bash
KVER_NUM="$(uname -r | sed 's/-microsoft.*//')"   # e.g. 6.18.33.2
cd ~
git clone --depth 1 --branch "linux-msft-wsl-${KVER_NUM}" \
    https://github.com/microsoft/WSL2-Linux-Kernel.git
cd WSL2-Linux-Kernel
```

If the tag doesn't exist, list what's available and pick the closest:

```bash
git ls-remote --tags https://github.com/microsoft/WSL2-Linux-Kernel.git \
  | grep "$(uname -r | grep -oE '^[0-9]+\.[0-9]+')"
```

## 3. Configure and build

```bash
# Match the running kernel exactly (vermagic + symbol CRCs)
zcat /proc/config.gz > .config

# Enable the MT7610U driver + dependencies as modules
./scripts/config --module CONFIG_MT76_USB
./scripts/config --module CONFIG_MT76x02_LIB
./scripts/config --module CONFIG_MT76x0_COMMON
./scripts/config --module CONFIG_MT76x0U
make olddefconfig

# Full build first (generates a consistent Module.symvers → matching CRCs)
make -j"$(nproc)"

# Build + install just the mt76 modules
make -j"$(nproc)" M=drivers/net/wireless/mediatek/mt76 modules
sudo make M=drivers/net/wireless/mediatek/mt76 modules_install
sudo depmod -a
```

## 4. Load the driver

```bash
sudo modprobe mt76x0u
dmesg | tail -20          # look for mt76x0u binding + firmware load
ip link                   # a wlanX interface should now exist
iw dev                    # confirms a wireless phy
```

## 5. Enter monitor mode

```bash
IFACE="$(iw dev | awk '/Interface/ {print $2; exit}')"

sudo iw reg set US                    # your regulatory domain
sudo airmon-ng check kill             # stop NetworkManager/wpa_supplicant
sudo ip link set "$IFACE" down
sudo iw dev "$IFACE" set type monitor
sudo ip link set "$IFACE" up
sudo iw dev "$IFACE" set channel 6    # optional
iw dev "$IFACE" info                  # verify: type monitor
```

## Troubleshooting

- **`modprobe: … disagrees about version of symbol`** — symbol CRC mismatch. Install all
  freshly built modules so everything is consistent, then retry:
  ```bash
  sudo make modules_install && sudo depmod -a && sudo modprobe mt76x0u
  ```
- **No `wlanX` after modprobe** — check `dmesg | tail -30`. A missing-firmware line means
  `linux-firmware` didn't provide `mt7610u.bin`; confirm `ls /lib/firmware/mediatek/mt7610u.bin`.
- **`No rule to make target 'modules'`** — you're building against the empty
  `/lib/modules/$(uname -r)/build`; use the cloned source tree instead (this procedure).
- **Missing 5 GHz channels** — set/confirm the regulatory domain: `sudo iw reg set US`,
  then `iw reg get`.
- **Dropped frames / injection unreliable** — a known USB/IP-over-WSL2 limitation. Prefer
  native Linux or a VM with direct USB passthrough for real capture work.
