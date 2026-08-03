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

# Enable the MT7610U driver. Edit .config DIRECTLY -- do NOT use
# `./scripts/config --module CONFIG_MT76x0U`: that helper upper-cases the
# symbol name, but this symbol has a lowercase 'x' (MT76x0U), so it looks for
# the nonexistent MT76X0U and silently does nothing. MT76x0U has a menu prompt
# and `select`s the rest of the stack, which olddefconfig then pulls in.
sed -i 's/^# CONFIG_MT76x0U is not set$/CONFIG_MT76x0U=m/' .config

# LOCALVERSION= is REQUIRED on EVERY make below (see note under this block).
make LOCALVERSION= olddefconfig
grep '^CONFIG_MT76' .config | grep -v 'is not set'   # confirm the stack is =m

# Full build first (generates a consistent Module.symvers → matching CRCs)
make -j"$(nproc)" LOCALVERSION=

# Build + install just the mt76 modules
make -j"$(nproc)" LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules
modinfo drivers/net/wireless/mediatek/mt76/mt76x0/mt76x0u.ko | grep vermagic
#   → must read exactly: 6.18.x-microsoft-standard-WSL2   (NO trailing '+')
sudo make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules_install
sudo depmod -a
```

> **Why `LOCALVERSION=` everywhere?** The WSL2 kernel is tagged
> `linux-msft-wsl-<ver>`, which `scripts/setlocalversion` does not recognize as a
> clean release tag. With `CONFIG_LOCALVERSION_AUTO` off it therefore appends a
> `+` to the release (e.g. `...WSL2+`). That breaks two things: `modules_install`
> targets a nonexistent `/lib/modules/...WSL2+/` directory (the `depmod` error
> you may have seen), and the modules get vermagic the running kernel rejects.
> `setlocalversion`'s own escape hatch is: *if the `LOCALVERSION` variable is set
> (even to empty), don't append `+`.* So pass `LOCALVERSION=` on every `make`.
> Note it must also be on the `sudo make ... modules_install` line, because that
> re-derives the release string.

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

- **`depmod: could not open directory /lib/modules/...WSL2+`** or **module vermagic ends
  in `+`** — you built without `LOCALVERSION=`. Rebuild with it (see the note above):
  ```bash
  rm -f include/config/kernel.release include/generated/utsrelease.h
  make -j"$(nproc)" LOCALVERSION= modules_prepare
  cat include/config/kernel.release          # must equal `uname -r`, no '+'
  make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 clean
  make -j"$(nproc)" LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules
  sudo make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules_install
  ```
- **`CONFIG_MT76x0U` keeps reverting to `is not set`** — you used
  `./scripts/config --module ...`, which no-ops on this lowercase-`x` symbol. Edit `.config`
  directly (`sed -i 's/^# CONFIG_MT76x0U is not set$/CONFIG_MT76x0U=m/' .config`) then
  `make LOCALVERSION= olddefconfig`.
- **`modprobe: … disagrees about version of symbol`** — symbol CRC mismatch. Install all
  freshly built modules so everything is consistent, then retry:
  ```bash
  sudo make LOCALVERSION= modules_install && sudo depmod -a && sudo modprobe mt76x0u
  ```
- **No `wlanX` after modprobe** — check `dmesg | tail -30`. A missing-firmware line means
  `linux-firmware` didn't provide `mt7610u.bin`; confirm `ls /lib/firmware/mediatek/mt7610u.bin`.
- **`No rule to make target 'modules'`** — you're building against the empty
  `/lib/modules/$(uname -r)/build`; use the cloned source tree instead (this procedure).
- **Missing 5 GHz channels** — set/confirm the regulatory domain: `sudo iw reg set US`,
  then `iw reg get`.
- **Dropped frames / injection unreliable** — a known USB/IP-over-WSL2 limitation. Prefer
  native Linux or a VM with direct USB passthrough for real capture work.
