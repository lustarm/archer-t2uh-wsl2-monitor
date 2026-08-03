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

### If `usbipd` prints "Loading vhci_hcd module" and nothing happens

That line is informational — it's `usbipd` running `modprobe vhci_hcd` inside WSL. If the
adapter never appears in `lsusb` afterwards, the module didn't load. On the WSL2 kernel
`vhci_hcd` is a **module** (`CONFIG_USBIP_VHCI_HCD=m`), not built in, so it needs a
populated `/lib/modules/$(uname -r)/`:

```bash
uname -r                          # note whether it ends in '+'
ls /lib/modules/$(uname -r)/      # must exist and be non-empty
lsmod | grep vhci                 # after a successful attach
```

**The trap:** if you boot a self-built kernel via `.wslconfig` (`kernel=C:\...\bzImage`),
its release string ends in `+` (e.g. `6.18.33.2-microsoft-standard-WSL2+`) and there is no
matching `/lib/modules/...WSL2+/` directory at all. Nothing can be modprobe'd — not
`vhci_hcd`, not `mt76x0u` — so USB passthrough is dead before you start. Install the
running kernel's modules from the source tree you built it with:

```bash
cd ~/WSL2-Linux-Kernel
make -j"$(nproc)"                 # no LOCALVERSION= — see §3, keeps the '+'
sudo make modules_install         # populates /lib/modules/...WSL2+/
sudo depmod -a
sudo modprobe vhci_hcd
```

Then re-attach from Windows and check `lsusb` again.

## 1. Install build dependencies + firmware

```bash
sudo apt update
sudo apt install -y build-essential flex bison libssl-dev libelf-dev bc \
                    dwarves linux-firmware wireless-regdb iw zstd
```

`linux-firmware` provides `mt7610u.bin`, which the driver needs to initialize the chip —
though on current releases it ships compressed, see §3b. `wireless-regdb` provides
`regulatory.db` (§5).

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

> **First decide whether you need `LOCALVERSION=`.** Read the box below before running
> anything here — passing it when you shouldn't (or vice versa) is the most common way to
> end up with modules that won't load.

```bash
# Match the running kernel exactly (vermagic + symbol CRCs)
zcat /proc/config.gz > .config

# Enable the MT7610U driver. Edit .config DIRECTLY -- do NOT use
# `./scripts/config --module CONFIG_MT76x0U`: that helper upper-cases the
# symbol name, but this symbol has a lowercase 'x' (MT76x0U), so it looks for
# the nonexistent MT76X0U and silently does nothing. MT76x0U has a menu prompt
# and `select`s the rest of the stack, which olddefconfig then pulls in.
sed -i 's/^# CONFIG_MT76x0U is not set$/CONFIG_MT76x0U=m/' .config

make LOCALVERSION= olddefconfig                       # ← see the box below
grep '^CONFIG_MT76' .config | grep -v 'is not set'    # confirm the stack is =m

# olddefconfig only writes .config; the build reads include/config/auto.conf.
# Sync them and generate the release string, then verify BOTH before the long build.
make LOCALVERSION= modules_prepare
grep '^CONFIG_MT76x0U=m' include/config/auto.conf     # must print the line
cat include/config/kernel.release                     # must equal `uname -r` exactly

# Full build first (generates a consistent Module.symvers → matching CRCs)
make -j"$(nproc)" LOCALVERSION=

# Build + install just the mt76 modules
make -j"$(nproc)" LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules
modinfo drivers/net/wireless/mediatek/mt76/mt76x0/mt76x0u.ko | grep vermagic
#   → must match `uname -r` exactly
sudo make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules_install
sudo depmod -a
```

> **Do I pass `LOCALVERSION=` or not?** It depends on which kernel is *booted*, so check
> `uname -r` first. The WSL2 kernel is tagged `linux-msft-wsl-<ver>`, which
> `scripts/setlocalversion` does not treat as a clean release tag, so it appends a `+` to
> the release (e.g. `...WSL2+`). Its escape hatch: *if the `LOCALVERSION` variable is set
> at all (even to empty), don't append `+`.*
>
> | Booted kernel | `uname -r` | What to pass |
> |---|---|---|
> | Stock Microsoft kernel | `…WSL2` | `LOCALVERSION=` on **every** `make` |
> | Your own build (`.wslconfig` `kernel=`) | `…WSL2+` | **nothing** — let it append `+` |
>
> Either way the goal is the same: `include/config/kernel.release` must come out
> byte-identical to `uname -r`. If it doesn't, `modules_install` writes to a
> `/lib/modules/<wrong-release>/` directory the kernel never looks in, and the modules
> carry vermagic it rejects. It must be consistent on the `sudo make … modules_install`
> line too, because that re-derives the release string.
>
> The rest of this document writes `LOCALVERSION=` for the stock-kernel case. If you're on
> a self-built `+` kernel, drop it from every command shown.

### 3b. Firmware (`mt7610u.bin`)

Current `linux-firmware` ships **`mt7610u.bin.zst`**. The kernel can load a compressed
firmware blob only if the matching decompressor is enabled — WSL2 kernels typically have
`CONFIG_FW_LOADER_COMPRESS_XZ=y` but **not** `..._ZSTD`, so the load fails and no `wlanX`
interface ever appears:

```bash
ls /lib/firmware/mediatek/mt7610u.bin*        # .zst only?
grep FW_LOADER_COMPRESS .config               # ZSTD listed?

# If zstd is unsupported, decompress it once:
sudo zstd -d /lib/firmware/mediatek/mt7610u.bin.zst -o /lib/firmware/mediatek/mt7610u.bin
```

## 4. Load the driver

```bash
sudo modprobe mt76x0u
dmesg | tail -20          # look for mt76x0u binding + firmware load
ip link                   # a wireless interface should now exist
iw dev                    # confirms a wireless phy
```

A healthy load looks like this:

```
mt76x0u 1-1:1.0: ASIC revision: 76100002 MAC revision: 76502000
mt76x0u 1-1:1.0: EEPROM ver:02 fae:01
ieee80211 phy0: Selected rate control algorithm 'minstrel_ht'
usbcore: registered new interface driver mt76x0u
mt76x0u 1-1:1.0 wlx503eaa57de8f: renamed from wlan0
```

Note the last line: predictable interface naming renames `wlan0` to **`wlx<mac>`**, so
don't hardcode `wlan0` — discover it with `iw dev`. (`mt76: loading out-of-tree module
taints kernel` is expected and harmless; the source is in-tree, the build isn't.)

## 5. Enter monitor mode

```bash
IFACE="$(iw dev | awk '/Interface/ {print $2; exit}')"

sudo iw reg set US                    # your regulatory domain
iw reg get                            # verify: 'country US', not 'country 00'
sudo airmon-ng check kill             # stop NetworkManager/wpa_supplicant
sudo ip link set "$IFACE" down
sudo iw dev "$IFACE" set type monitor
sudo ip link set "$IFACE" up
sudo iw dev "$IFACE" set channel 6    # optional
iw dev "$IFACE" info                  # verify: type monitor
```

## Troubleshooting

- **`usbipd` says "Loading vhci_hcd module", adapter never appears** — see §0. Usually a
  self-built kernel with no `/lib/modules/$(uname -r)/` directory.
- **`depmod: could not open directory /lib/modules/...WSL2+`** or **module vermagic doesn't
  match `uname -r`** — your `LOCALVERSION` handling doesn't match the booted kernel (see the
  box in §3). Regenerate and check the release string before rebuilding:
  ```bash
  rm -f include/config/kernel.release include/generated/utsrelease.h
  make -j"$(nproc)" LOCALVERSION= modules_prepare   # drop LOCALVERSION= on a '+' kernel
  cat include/config/kernel.release                 # must equal `uname -r`
  make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 clean
  make -j"$(nproc)" LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules
  sudo make LOCALVERSION= M=drivers/net/wireless/mediatek/mt76 modules_install
  ```
- **The `M=` build prints only `MODPOST Module.symvers` and builds nothing (exit 0)** —
  `.config` has `CONFIG_MT76x0U=m` but `include/config/auto.conf` doesn't, so `obj-m` is
  empty. `olddefconfig` alone doesn't sync it; run `make modules_prepare` (or a full
  `make`) first, then confirm with `grep CONFIG_MT76x0U include/config/auto.conf`.
- **`CONFIG_MT76x0U` keeps reverting to `is not set`** — either you used
  `./scripts/config --module ...` (no-ops on this lowercase-`x` symbol), or you re-ran a
  step that does `zcat /proc/config.gz > .config` and the *running* kernel's own config
  lacks the symbol, which silently undoes it. Re-apply the `sed` after any re-seed.
- **`modprobe: … disagrees about version of symbol`** — symbol CRC mismatch. Install all
  freshly built modules so everything is consistent, then retry:
  ```bash
  sudo make LOCALVERSION= modules_install && sudo depmod -a && sudo modprobe mt76x0u
  ```
- **No wireless interface after modprobe** — check `dmesg | tail -30`. `Direct firmware
  load for mediatek/mt7610u.bin failed with error -2` means the blob is missing or still
  zstd-compressed; see §3b. Also remember the interface is named `wlx<mac>`, not `wlan0`.
- **`cfg80211: failed to load regulatory.db`** — `wireless-regdb`/`linux-firmware` wasn't
  installed yet when `cfg80211` first asked for it. `iw reg get` will show `country 00`
  (world domain), leaving 5 GHz passive-scan only. Install it, then reload:
  ```bash
  sudo modprobe -r mt76x0u && sudo modprobe cfg80211 && sudo iw reg set US && iw reg get
  ```
- **`No rule to make target 'modules'`** — you're building against the empty
  `/lib/modules/$(uname -r)/build`; use the cloned source tree instead (this procedure).
- **Missing 5 GHz channels** — set/confirm the regulatory domain: `sudo iw reg set US`,
  then `iw reg get`. If it still reads `country 00`, see the `regulatory.db` entry above.
- **Dropped frames / injection unreliable** — a known USB/IP-over-WSL2 limitation. Prefer
  native Linux or a VM with direct USB passthrough for real capture work.
