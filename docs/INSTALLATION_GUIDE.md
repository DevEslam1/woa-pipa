# Windows 11 ARM64 Installation Guide — Xiaomi Pad 6 (`pipa`)

This guide covers end-to-end deployment of **Windows 11 Pro ARM64** on **Xiaomi Pad 6 (`pipa`, Snapdragon 870 / SM8250-AC)** across all **128 GB, 256 GB, and 512 GB** storage variants using either:

1. **Pad-only / Linux-host installation** ([`scripts/linux/`](../scripts/linux/README.md)) over USB Mass Storage (`AutoMassStorageDxe` or `msc_sda.sh`), without requiring a Windows PC.
2. **Windows-host installation** ([`scripts/windows/`](../scripts/windows/)) using `pipa_disk_lib.ps1`, `phase2_install.ps1`, `phase5_drivers.ps1`, and `phase11_gpu_stack.ps1`.

For Adreno 650 GPU, MDSS Display, and Venus video bring-up after base Windows installation, see [`docs/GPU_BRINGUP_GUIDE.md`](GPU_BRINGUP_GUIDE.md).

---

## 1. Mandatory Safety Rules

1. **Never permanently flash an untested UEFI image.** Always test first with:
   ```sh
   fastboot boot Mu-pipa-qpep8250.img
   ```
2. **Never accept Windows "Initialize Disk" or "Format" prompts** when exporting the tablet's UFS storage over USB Mass Storage.
3. **Never touch protected Qualcomm/Android partitions** (`persist`, `persistbak`, `modem_a`/`b`, `modemst1`/`2`, `fsc`, `fsg`, `boot_a`/`b`, `xbl*`, `abl*`, `super`, `misc`, `metadata`, `frp`, `keystore`). Only `userdata` (during initial partitioning) and the created `esp` + `win` partitions are modified.
4. **Never install `PPMSettings-8250Profiles.wd.ppkg`** or incompatible Kona BSP drivers (`qcspi8250`, `qcwlan8250`, `qcuart8250`, `qcbtfmuart8250`).
5. **Never commit proprietary files** (`.wim`, `.img`, `.mbn`, `.sys`, `.cat`, `.pfx`, `.cer`, touch/BT firmware, or Kona BSP drivers) into `woa-pipa/`. Keep them outside the repository (e.g. under a local `artifacts/`, `staged_drivers/`, `kona_bsp/`, or `pipa_firmware/` workspace directory).

---

## 2. Dynamic 128 GB / 256 GB / 512 GB Storage Layout

Xiaomi Pad 6 (`pipa`) UFS 3.1 LUN0 (`/dev/block/sda`) always uses **4096-byte logical and physical sectors** with a **GPT** partition table, regardless of whether the device is a **128 GB**, **256 GB**, or **512 GB** model.

Previously, `scripts/windows/` hardcoded 256 GB constants (`253461790720` bytes total, `p34`/`p35`, `241330814976` bytes Windows size). Both the Linux installer and refactored Windows scripts (`pipa_disk_lib.ps1`) now resolve partitions **dynamically**:

- **Disk detection**: Matches USB 4096-byte logical-sector GPT disks within 128/256/512 GB UFS bounds (`95 GB .. 600 GB`) whose raw GPT contains Xiaomi/Qualcomm UFS signature partitions (`persist`/`super`/`misc`).
- **Partition lookup**: Resolves `esp` and `win` dynamically by **GPT partition name** (`esp` / `win`) and GPT type GUID (`c12a7328-f81f-11d2-ba4b-00a0c93ec93b` for ESP, `ebd0a0a2-b9e5-4433-87c0-68b6b72699c7` for Windows), matching the Windows `PartitionNumber` by byte offset rather than assuming slot `34` or `35`.
- **1 MiB alignment**: New `esp` (`>= 260 MiB` for 4K FAT32, default `1024 MiB`) and `win` (`>= 20 GiB`) partitions are aligned to `1 MiB` (`256 x 4096`-byte sectors).

| Storage Variant | Typical LUN0 (`sda`) Size | Recommended `esp` | `win` (Single-OS `replace-userdata`) | `win` (Dual-Boot `split-userdata`) |
|---|---:|---:|---:|---:|
| **128 GB** | ~115–125 GB | `512`–`1024 MiB` FAT32 | Remainder (~104–112 GiB) | e.g. `48–64 GiB` (keep `>= 8 GiB` `userdata`) |
| **256 GB** | ~253.46 GB (`236.05 GiB`) | `1024 MiB` FAT32 | Remainder (~224.7 GiB) | e.g. `96–128 GiB` |
| **512 GB** | ~490–510 GB | `1024 MiB` FAT32 | Remainder (~455–475 GiB) | e.g. `192–256 GiB` |

> **Note:** Legacy diagnostic/utility scripts not part of the core install/driver/GPU pipeline (such as `phase4_collect.ps1`, `phase4b_uefi_msc.ps1`, `phase4c_dump.ps1`, `phase5_undo2.ps1`, and `phase9_kdnet.ps1`) still retain 256 GB checks unless explicitly updated for your partition layout.

---

## 3. Prerequisites & CI Artifacts

### 3.1 Build or Download UEFI & Drivers from GitHub Actions

1. **UEFI images (`pipa-uefi-images`)** from [`.github/workflows/build-uefi.yml`](../.github/workflows/build-uefi.yml) (see [`uefi/BUILD.md`](../uefi/BUILD.md)):
   - `Mu-pipa-qpep8250.img` — Production `RELEASE` image (`QualcommPEP`, GPU, BT, Touch, Backlight, `PcieInitDxe` + `--pcie-nopep`).
   - `Mu-pipa-pcie-dbg.img` — `DEBUG` build with on-screen framebuffer `PcieInit`/DXE logs.
   - `Mu-pipa-automsc.img` — `AutoMassStorageDxe` installer/recovery image (exports UFS LUN0 over USB Mass Storage on `ReadyToBoot`; Volume Up reboots).
   - `pipa_k-DSDT.aml`, `MD5SUMS.txt`, `SHA256SUMS.txt`.
2. **ARM64 test-signed drivers (`pipa-drivers-arm64`)** from [`.github/workflows/qcpep8250-arm64.yml`](../.github/workflows/qcpep8250-arm64.yml):
   - `qcpep8250/` (`qcpep.sys`, `qcpep8250.inf`, `qcpep.cat`)
   - `ktz8866/` (`ktz8866.sys`, `ktz8866.inf`, `ktz8866.cat`)
   - `nt36532spi/` (`nt36532spi.sys`, `nt36532spi.inf`, `nt36532spi.cat`)
   - `pipapwr/` (`pipapwr.sys`, `pipapwr.inf`, `pipapwr.cat`)
   - `pipa_test_cert.cer` and `pipa_test_cert.pfx` (password: `pipa`), plus `MD5SUMS.txt` and `SHA256SUMS.txt`.
3. **External user-supplied materials** (never committed to Git):
   - Windows 11 ARM64 `install_pro.wim` (22621 / 23H2 recommended).
   - WOA-Project Kona BSP (`kona_bsp/Drivers/`) for base SoC drivers (`batch_base.txt`) and GPU `_DEP` drivers (`batch_gpu_deps.txt`).
   - Xiaomi `pipa` firmware files (`nt36532_csot.bin` / `nt36532_tianma.bin` for touch, `htbtfw20.tlv` / `htnv20.bin` for QCA6390 Bluetooth, plus `a650_zap` / `venus` processed via [`scripts/prepare_pipa_gpu_driver.py`](../scripts/prepare_pipa_gpu_driver.py)).

Verify downloaded CI artifacts before use:

```bash
md5sum -c MD5SUMS.txt
sha256sum -c SHA256SUMS.txt
```

---

## 4. Phase 0 — Partition Inventory & Backups (Recommended)

Before any repartitioning, back up all critical non-userdata partitions (including `persist`, `persistbak`, `modem*`, `boot_a`, `boot_b`, `fsc`, `fsg`, `modemst1`, `modemst2`, and primary/backup GPT headers) to external storage.

- On Windows: run `scripts\windows\RUN_PHASE0B.bat` (`phase0b_verify.ps1`) in TWRP/recovery.
- On Linux: back up `/dev/block/by-name/*` (excluding `userdata`, `super`, `cache`, `metadata`) and `sgdisk --backup=gpt_sda.bin /dev/sdX` off-device.

---

## 5. Option A: Pad-Only / Linux-Host Installation (`scripts/linux/`)

Full command reference: [`scripts/linux/README.md`](../scripts/linux/README.md).

1. **Export UFS LUN0 over USB Mass Storage**:
   - Either `fastboot boot Mu-pipa-automsc.img` (auto-exports whole UFS LUN0 over USB MSC),
   - Or `fastboot boot Mu-pipa-qpep8250.img` and hold **Volume Down** at the Silicium logo,
   - Or in TWRP/recovery run [`scripts/android/msc_sda.sh`](../scripts/android/msc_sda.sh).
2. **Verify 4K sector geometry & GPT layout (read-only `--dry-run`)**:
   ```bash
   python3 -B scripts/linux/install_woa_pipa.py --device /dev/sdX --mode inspect-only
   python3 -B scripts/linux/install_woa_pipa.py \
     --device /dev/sdX \
     --mode replace-userdata \
     --esp-mib 1024 \
     --wim /path/to/install_pro.wim
   ```
   Use `--mode split-userdata --win-size 96G` instead of `--mode replace-userdata` if keeping a shrunk Android `userdata` partition (remember to shrink/format Android's filesystem cleanly before booting Android).
3. **Execute installation (`--apply`)**:
   ```bash
   sudo python3 -B scripts/linux/install_woa_pipa.py \
     --device /dev/sdX \
     --mode replace-userdata \
     --esp-mib 1024 \
     --wim /path/to/install_pro.wim \
     --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
     --kona-drivers /path/to/kona_bsp/Drivers \
     --firmware-dir /path/to/pipa_firmware \
     --apply
   ```
   This backs up the original GPT outside the repo, writes 1 MiB-aligned 4K Primary + Backup GPT headers, formats FAT32 `ESP` + NTFS `Windows`, applies `install_pro.wim` via `wimlib-imagex`, populates `\EFI\Microsoft\Boot\bootmgfw.efi`, `\EFI\Boot\bootaa64.efi`, and `BCD` (`testsigning`, `nointegritychecks`, `recoveryenabled=no`, `IgnoreAllFailures`), and invokes `stage_drivers_offline.py` to stage drivers, firmware blobs, and `Windows\Panther\unattend.xml` (`offlineServicing` `Microsoft-Windows-PnpCustomizationsNonWinPE` `DriverPaths` + `specialize` + `oobeSystem`).
4. **First UEFI boot**:
   Press **Volume Up** on `AutoMassStorageDxe` (or reboot to fastboot) and test-boot:
   ```bash
   fastboot boot Mu-pipa-qpep8250.img
   ```

---

## 6. Option B: Windows-Host Installation (`scripts/windows/`)

On a Windows 10/11 PC with ADB/Fastboot at `C:\platform-tools\`, place `install_pro.wim` and `kona_bsp\Drivers` in the workspace:

1. **Create `esp` and `win` GPT partitions** (if starting from stock Android `userdata`) — e.g. via `install_woa_pipa.py --gpt-only --apply` on Linux or `parted`/`sgdisk` in recovery.
2. **Deploy Windows (`phase2_install.ps1`)**:
   Run `scripts\windows\RUN_PHASE2_INSTALL.bat` as Administrator.
   - Uses `pipa_disk_lib.ps1` (`Find-PipaDisk`, `Resolve-PipaPartitions`) to detect 128/256/512 GB 4K USB `pipa` GPT disks and resolve `esp` and `win` dynamically by GPT name/type/offset.
   - Prompts for exact `YES`, formats `win` (NTFS) and `esp` (FAT32), runs `dism /Apply-Image`, copies `scripts\windows\unattend.xml`, sets `OsDefaultRoleSwitchMode=1` and `PreventDeviceEncryption=1`, runs `bcdboot`, and sets BCD test-signing + `IgnoreAllFailures`.
3. **Inject base drivers BEFORE first boot (`phase5_drivers.ps1`)**:
   Run `scripts\windows\RUN_PHASE5_BATCH_BASE.bat` (or pass `-Batch batch_base.txt`) while the tablet is in UEFI Mass Storage (`Vol Down` at Silicium logo).
   - Snapshots `Windows\System32\config` (`LAST_CONFIG_SNAPSHOT.txt`), sets `CrashControl`, installs `C:\pipa-logs\dump.cmd`, injects `batch_base.txt` via DISM, and detaches the temporary drive letter cleanly.
4. **First UEFI boot (`phase3_boot.ps1`)**:
   ```bat
   fastboot boot Mu-pipa-qpep8250.img
   ```
   Wait for `specialize` and `oobeSystem` auto-logon (`pipa` / placeholder password in `unattend.xml` — change `CHANGE_ME` before deploying!).

---

## 7. Post-Install Bring-Up: Custom Drivers, Wi-Fi/BT, and Adreno 650 GPU

1. **Custom `pipa` drivers**: Stage/inject `qcpep8250`, `ktz8866`, `nt36532spi` (plus `nt36532_csot.bin` / `nt36532_tianma.bin` in `Windows\System32\drivers\`), and `pipapwr` (plus `htbtfw20.tlv` / `htnv20.bin` in `Windows\System32\drivers\`) with `pipa_test_cert.cer` trusted in offline `AuthRoot` and `TrustedPublisher`.
2. **Adreno 650 GPU / Display / Venus stack**: Follow [`docs/GPU_BRINGUP_GUIDE.md`](GPU_BRINGUP_GUIDE.md) (`scripts/prepare_pipa_gpu_driver.py` + `phase11_gpu_stack.ps1 -Stage Deps` then `-Stage Gpu`, or `stage_drivers_offline.py --gpu-stage deps` / `gpu`).
3. **Kernel debugging (optional)**: Use `RUN_PHASE9_KD_ON.bat` / `RUN_PHASE9_KD_OFF.bat` (note: update `phase9_kdnet.ps1` if running on non-256 GB partition maps).
4. **Permanent UEFI flash (only after full stability verification)**:
   Never flash until `fastboot boot Mu-pipa-qpep8250.img` boots cleanly across cold reboots and you have a verified `boot_a.img` backup (`fastboot flash boot_a ...`).

---

## 8. Troubleshooting & Recovery

- **Blue screen or driver boot loop**: Boot back into UEFI Mass Storage (`Vol Down` or `Mu-pipa-automsc.img`) and restore the registry snapshot recorded in `LAST_CONFIG_SNAPSHOT.txt` (or `pipa-offline-backup-*` for Linux staging). If `PPMSettings-8250Profiles.wd.ppkg` was accidentally applied, delete it from `Windows\Provisioning\Packages\` before restoring the registry, or perform a clean Windows reapply.
- **No boot device / BCD error (`0xc000000e` / `0xc0000225`)**: Verify `esp` is FAT32 (`>= 260 MiB` on 4K sectors), GPT type `c12a7328-f81f-11d2-ba4b-00a0c93ec93b`, and that `BCD` device/osdevice GUIDs match the live GPT `DiskGUID`, `esp` `UniquePartitionGUID`, and `win` `UniquePartitionGUID`.
- **PCIe0 / Wi-Fi inspection**: Boot `Mu-pipa-pcie-dbg.img` via `fastboot boot` to view on-screen `PcieInit:` link training and Bus 1 enumeration diagnostics.
