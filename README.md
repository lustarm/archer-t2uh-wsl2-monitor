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

### Two WSL2-specific gotchas (baked into the script)

1. **Always build with `LOCALVERSION=`.** The WSL2 kernel is tagged
   `linux-msft-wsl-<ver>`, which `scripts/setlocalversion` doesn't recognize as a clean
   release tag, so it appends `+` to the kernel release (`…WSL2+`). That makes
   `modules_install` target a nonexistent `/lib/modules/…WSL2+/` directory and gives
   modules a vermagic the running kernel rejects. Passing `LOCALVERSION=` (empty) on every
   `make` — including `sudo make … modules_install` — suppresses the `+`.
2. **Enable `CONFIG_MT76x0U` by editing `.config` directly, not via `scripts/config`.**
   That helper upper-cases the symbol name, but this symbol has a lowercase `x`
   (`MT76x0U`), so the helper silently no-ops and the option never enables.

---

## Prerequisites

- **Windows side:** attach the adapter into WSL with
  [`usbipd-win`](https://github.com/dorssel/usbipd-win):
  ```powershell
  usbipd list
  usbipd attach --wsl --busid <BUSID>
  ```
  Confirm inside WSL with `lsusb` → you should see `148f:761a … MT7610U`.
- **WSL side:** a WSL2 distro with internet, `git`, `gcc`/`make`, and sudo. The script
  installs the rest (`flex bison libssl-dev libelf-dev bc dwarves linux-firmware iw`).

---

## What the script does

`scripts/setup_mt7610u_monitor.sh`, step by step:

1. Verifies the MT7610U is visible in `lsusb` (fails early if not attached).
2. Installs build dependencies + firmware (`linux-firmware` provides `mt7610u.bin`).
3. Clones the **exact** matching kernel source tag, derived from `uname -r`
   (e.g. `linux-msft-wsl-6.18.33.2`).
4. Seeds `.config` from `/proc/config.gz`, enables `CONFIG_MT76x0U` + deps as modules,
   runs a full `make` (for matching CRCs), then builds the `mt76` modules.
5. Installs the `mt76` modules, `depmod`, and `modprobe mt76x0u` — with an automatic
   fallback to a full `modules_install` if it hits a symbol-CRC mismatch.
6. Auto-detects the wireless interface name (does **not** assume `wlan0`).
7. Sets the regulatory domain, stops interfering services, and switches the interface to
   **monitor mode**, printing capture/revert instructions.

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

## Known limitations

- **USB/IP over WSL2 is flaky for RF work.** Monitor-mode capture and especially packet
  injection can drop frames due to USB/IP latency. For serious work, a native Linux boot
  or a VM with direct USB passthrough behaves far better.
- **5 GHz channels** depend on your regulatory domain and `regulatory.db`. If channels are
  missing, set the domain (`sudo iw reg set US`) and confirm with `iw reg get`.
- The exact kernel-source tag must exist upstream. If Microsoft hasn't published a tag for
  your precise `uname -r`, use the closest matching one and expect to rebuild on kernel
  updates.

---

## References

- MT7610U mainline driver: `drivers/net/wireless/mediatek/mt76` (`mt76x0u`)
- WSL2 kernel source: <https://github.com/microsoft/WSL2-Linux-Kernel>
- usbipd-win: <https://github.com/dorssel/usbipd-win>
