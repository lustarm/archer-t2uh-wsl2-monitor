# Archer T2UH (MT7610U) — Monitor Mode on WSL2

Getting a **TP-Link Archer T2UH** USB Wi-Fi adapter (MediaTek **MT7610U**, USB ID
`148f:761a`) working — and into **monitor mode** — inside **WSL2**.

This repo documents the full diagnosis of why the *vendor* driver won't build, and
provides a single script that builds the correct **in-tree `mt76x0u`** driver against
your running WSL2 kernel and switches the adapter into monitor mode.

> ⚠️ **Scope / ethics.** Monitor mode is for capturing traffic on networks you own or
> are explicitly authorized to test. Use it lawfully.

---

## TL;DR

```bash
# adapter already attached to WSL via usbipd-win, then:
./scripts/setup_mt7610u_monitor.sh
```

Run as your normal user (not `sudo`). Budget ~20–40 min for the one-time kernel build.

---

## The problem

The starting point was the classic move: `sudo make` on the TP-Link vendor driver
(`Archer_T2UH_Linux/Driver`). It fails. Working through it uncovered **four** stacked
issues, only the last of which actually matters.

### 1. File ownership (the visible error)
Every file in the vendor driver tree was owned by `root`, not the user. The vendor
Makefile's first step overwrites a file in-place (`cp -f … Makefile`), which fails with
*Permission denied*. Reaching for `sudo` masks this and creates new problems — it is not
the real fix.

### 2. No kernel build tree
```
/lib/modules/6.18.*-microsoft-standard-WSL2/build   →   (empty: no Makefile, no scripts/)
```
Building any kernel module needs the matching kernel headers/build tree. WSL2's kernel is
a **custom Microsoft build** and does **not** ship headers via
`apt install linux-headers-$(uname -r)`. Without them you get
`No rule to make target 'modules'`.

### 3. The vendor driver is ~12 years too old
The newest kernel the vendor code knows about is **3.14**; the WSL2 kernel here is
**6.18**. It uses the removed `SUBDIRS=` out-of-tree build syntax (gone in kernel 5.x, now
`M=`) and many kernel APIs that no longer exist. It will not compile on a modern kernel
without heavy porting — and it's unnecessary (see below).

### 4. The real blocker: the WSL2 kernel lacks the MT7610U driver
The MT7610U has been supported by the **mainline** Linux driver `mt76x0u` since ~kernel
4.19 — so the vendor driver is not needed at all. But the WSL2 kernel was compiled
**without** it:

```
# CONFIG_MT76x0U is not set        ← driver missing
CONFIG_CFG80211=m                  ← wireless stack present (good)
CONFIG_MAC80211=m                  ← wireless stack present (good)
CONFIG_MODVERSIONS=y               ← modules need matching symbol CRCs
```

So there is no driver to bind the device and no `wlan0` ever appears. The fix is to build
`mt76x0u` (plus its `mt76*` dependencies) against the **matching WSL2 kernel source** and
load it into the running kernel.

---

## Why we can add a module without swapping the kernel

Two config facts make a no-reboot solution possible:

- **`CONFIG_MODVERSIONS=y`** — a freshly built module must present symbol CRCs matching the
  running kernel. Building from the **exact same source tag + the running `.config`**
  produces matching CRCs. (The build then does a full `make` first, which is what generates
  a consistent `Module.symvers`.)
- **No `CONFIG_MODULE_SIG_FORCE`** — unsigned modules are allowed to load.

Because the module's *vermagic* string (`6.18.x-microsoft-standard-WSL2 SMP preempt …`)
and CRCs both match, `modprobe` loads it straight into the running kernel. We're simply
adding a module Microsoft left out — no new kernel image, no `.wslconfig` edit, no reboot.

### Five WSL2-specific gotchas (baked into the script)

1. **`LOCALVERSION` must match the kernel you actually booted — don't hardcode it.** The
   WSL2 kernel is tagged `linux-msft-wsl-<ver>`, which `scripts/setlocalversion` doesn't
   recognize as a clean release tag, so it appends `+` to the kernel release (`…WSL2+`).
   Setting the `LOCALVERSION` variable (even to empty) suppresses that `+`. Which you want
   depends on `uname -r`:

   | Booted kernel | `uname -r` | Pass on every `make` |
   |---|---|---|
   | Stock Microsoft kernel | `…WSL2` | `LOCALVERSION=` |
   | Your own build (`.wslconfig` `kernel=`) | `…WSL2+` | *nothing* |

   The goal either way: `include/config/kernel.release` must come out byte-identical to
   `uname -r`, or `modules_install` writes to a `/lib/modules/` directory the kernel never
   reads and the modules carry vermagic it rejects. The script derives this from
   `uname -r` and verifies the release string *before* the long build.
2. **Enable `CONFIG_MT76x0U` by editing `.config` directly, not via `scripts/config`.**
   That helper upper-cases the symbol name, but this symbol has a lowercase `x`
   (`MT76x0U`), so the helper silently no-ops and the option never enables.
3. **`olddefconfig` isn't enough — sync `auto.conf`.** The build reads
   `include/config/auto.conf`, not `.config`. Until a build step syncs them, an `M=` build
   of the `mt76` subdir sees an empty `obj-m`, prints only `MODPOST Module.symvers`, builds
   **nothing**, and exits `0`. Run `make modules_prepare` and confirm the symbol landed in
   `auto.conf`.
4. **The firmware ships zstd-compressed.** Current `linux-firmware` provides
   `mt7610u.bin.zst`, but WSL2 kernels enable `CONFIG_FW_LOADER_COMPRESS_XZ` and *not*
   `..._ZSTD` — so the driver loads, the firmware request fails with `error -2`, and no
   interface appears. Decompress it once with `zstd -d`.
5. **A self-built kernel breaks USB passthrough itself.** `vhci_hcd` is a module
   (`CONFIG_USBIP_VHCI_HCD=m`). Boot your own `bzImage` via `.wslconfig` without running
   `make modules_install`, and `/lib/modules/$(uname -r)/` doesn't exist — so `usbipd`
   prints `Loading vhci_hcd module`, loads nothing, and the adapter never reaches WSL.
   Chicken-and-egg: you can't set up the adapter on a kernel that can't attach it.

---

## Prerequisites

- **Windows side:** attach the adapter into WSL with
  [`usbipd-win`](https://github.com/dorssel/usbipd-win):
  ```powershell
  usbipd list
  usbipd attach --wsl --busid <BUSID>
  ```
  Confirm inside WSL with `lsusb` → you should see `148f:761a … MT7610U`.

  If `usbipd` prints `Loading vhci_hcd module` and the adapter never shows up in `lsusb`,
  check `lsmod | grep vhci` and `ls /lib/modules/$(uname -r)/` — see gotcha 5 above and
  [§0 of the manual steps](docs/manual-steps.md).
- **WSL side:** a WSL2 distro with internet, `git`, `gcc`/`make`, and sudo. The script
  installs the rest (`flex bison libssl-dev libelf-dev bc dwarves linux-firmware
  wireless-regdb iw zstd`).

---

## What the script does

`scripts/setup_mt7610u_monitor.sh`, step by step:

1. Picks the right `LOCALVERSION` handling from `uname -r`, and checks the running kernel
   has a `/lib/modules/` directory at all (fails early with the fix if not).
2. Verifies the MT7610U is visible in `lsusb` (fails early if not attached, and points at
   `vhci_hcd` if that's why).
3. Installs build dependencies + firmware (`linux-firmware` provides `mt7610u.bin`).
4. Clones the **exact** matching kernel source tag, derived from `uname -r`
   (e.g. `linux-msft-wsl-6.18.33.2`).
5. Seeds `.config` from `/proc/config.gz`, enables `CONFIG_MT76x0U` + deps as modules, then
   runs `modules_prepare` and asserts both that `auto.conf` picked the symbol up and that
   `kernel.release` equals `uname -r` — before committing to the ~30 min build.
6. Runs a full `make` (for matching CRCs), builds the `mt76` modules, and verifies the
   `.ko` actually exists and carries the running kernel's vermagic.
7. Installs the `mt76` modules, `depmod`, and `modprobe mt76x0u` — with an automatic
   fallback to a full `modules_install` if it hits a symbol-CRC mismatch.
8. Decompresses `mt7610u.bin.zst` if the kernel can't read zstd firmware.
9. Auto-detects the wireless interface name (does **not** assume `wlan0` — predictable
   naming renames it to `wlx<mac>`).
10. Sets the regulatory domain (warning if it's still the `country 00` world domain),
    stops interfering services, and switches the interface to **monitor mode**, printing
    capture/revert instructions.

The slow steps are **idempotent**: re-running skips the clone if the source already exists.

### Knobs

```bash
CHANNEL=6    ./scripts/setup_mt7610u_monitor.sh   # lock a channel after setup
REGDOMAIN=GB ./scripts/setup_mt7610u_monitor.sh   # regulatory domain (default: US)
```

---

## Manual steps (if you prefer not to use the script)

See [`docs/manual-steps.md`](docs/manual-steps.md) for the same procedure broken out as
individual commands, plus troubleshooting.

---

## Verifying / using monitor mode

```bash
iw dev                                 # find the interface + confirm a wireless phy exists
iw dev <iface> info                    # should show: type monitor
sudo airodump-ng <iface>               # capture

# revert to normal (managed) mode:
sudo ip link set <iface> down
sudo iw dev <iface> set type managed
sudo ip link set <iface> up
```

---

### Confirmed working

On WSL2 kernel `6.18.33.2-microsoft-standard-WSL2` (Ubuntu, usbipd-win passthrough):

```
mt76x0u 1-1:1.0: ASIC revision: 76100002 MAC revision: 76502000
mt76x0u 1-1:1.0: EEPROM ver:02 fae:01
ieee80211 phy0: Selected rate control algorithm 'minstrel_ht'
usbcore: registered new interface driver mt76x0u
mt76x0u 1-1:1.0 wlx503eaa57de8f: renamed from wlan0
```

```
phy#0
        Interface wlx523eaa57de8f
                type monitor
                channel 6 (2437 MHz), width: 20 MHz (no HT)
                txpower 14.00 dBm
```

`mt76: loading out-of-tree module taints kernel` is expected — the *source* is in-tree, the
*build* isn't.

---

## Known limitations

- **USB/IP over WSL2 is flaky for RF work.** Monitor-mode capture and especially packet
  injection can drop frames due to USB/IP latency. For serious work, a native Linux boot
  or a VM with direct USB passthrough behaves far better.
- **5 GHz channels** depend on your regulatory domain and `regulatory.db`. If channels are
  missing, set the domain (`sudo iw reg set US`) and confirm with `iw reg get`. If `dmesg`
  showed `cfg80211: failed to load regulatory.db`, `cfg80211` asked for the file before
  `linux-firmware`/`wireless-regdb` was installed; `iw reg get` then stays on `country 00`
  (world domain) and 5 GHz is passive-scan only until you reload `cfg80211`.
- The exact kernel-source tag must exist upstream. If Microsoft hasn't published a tag for
  your precise `uname -r`, use the closest matching one and expect to rebuild on kernel
  updates.

---

## References

- MT7610U mainline driver: `drivers/net/wireless/mediatek/mt76` (`mt76x0u`)
- WSL2 kernel source: <https://github.com/microsoft/WSL2-Linux-Kernel>
- usbipd-win: <https://github.com/dorssel/usbipd-win>
