# Pad-Only & Linux-Host Installation Tooling (`scripts/linux/`)

Pure-Python 3 stdlib tools for installing **Windows 11 ARM64** onto **Xiaomi Pad 6 (`pipa`, 128 GB / 256 GB / 512 GB UFS LUN0)** from Linux, Termux/recovery, or another Android/Linux device over USB Mass Storage — without needing a Windows PC.

For the full end-to-end installation guide (including Windows host usage), see [`docs/INSTALLATION_GUIDE.md`](../../docs/INSTALLATION_GUIDE.md). For Adreno 650 GPU / display bring-up after base installation, see [`docs/GPU_BRINGUP_GUIDE.md`](../../docs/GPU_BRINGUP_GUIDE.md). For USB Type-C / PD / Battery bring-up, see [`docs/TYPEC_BATTERY_GUIDE.md`](../../docs/TYPEC_BATTERY_GUIDE.md). For PCIe0 / QCA6390 Wi-Fi bring-up, see [`docs/WIFI_BRINGUP_GUIDE.md`](../../docs/WIFI_BRINGUP_GUIDE.md). For Audio (ADSP + quad `AW88261` speaker amps) bring-up, see [`docs/AUDIO_BRINGUP_GUIDE.md`](../../docs/AUDIO_BRINGUP_GUIDE.md).

---

## Scripts

| Script | Purpose | Default Safety |
|---|---|---|
| [`install_woa_pipa.py`](install_woa_pipa.py) | 4K-sector GPT parser/validator/splitter (`128 GB` / `256 GB` / `512 GB`), FAT32 `esp` + NTFS `win` formatting, `wimlib-imagex` apply, UEFI `bootmgfw.efi` + `BCD` setup | `--dry-run` (read-only unless `--apply` or `--execute`) |
| [`stage_drivers_offline.py`](stage_drivers_offline.py) | Offline staging of CI drivers, Kona BSP batches, `staged_drivers`, touch/BT/Zap/Audio firmware, `unattend.xml` (`offlineServicing` `Microsoft-Windows-PnpCustomizationsNonWinPE` `DriverPaths`), and `.reg` / `hivexregedit` settings | `--dry-run` (read-only unless `--apply` or `--execute`) |

Both scripts set `sys.dont_write_bytecode = True`, use only Python 3 standard library modules (invoking standard Linux system tools at apply time), and never bundle proprietary binaries inside `woa-pipa/`.

---

## Prerequisites on Linux Host

```bash
# Ubuntu / Debian
sudo apt update
sudo apt install -y python3 dosfstools ntfs-3g wimtools parted util-linux
# Optional (for direct offline SYSTEM/SOFTWARE/BCD hive merging):
sudo apt install -y libwin-hivex-perl
```

---

## Step 1: Export Tablet UFS LUN0 (`4096`-Byte Sectors)

Export the **whole** `/dev/block/sda` UFS LUN0 (never a single partition) using one of:

1. **UEFI Mass Storage**: Boot `Mu-pipa-qpep8250.img` (`fastboot boot Mu-pipa-qpep8250.img`) and hold **Volume Down** at the Silicium boot screen, or boot `Mu-pipa-automsc.img` (`AutoMassStorageDxe` exports UFS LUN0 on `ReadyToBoot` and shows a green screen).
2. **TWRP / Recovery ADB**:
   ```bash
   adb push scripts/android/msc_sda.sh /tmp/msc_sda.sh
   adb shell 'chmod 755 /tmp/msc_sda.sh && sh /tmp/msc_sda.sh'
   ```

Identify the resulting whole disk on Linux (verify `4096` logical block size and `disk` type, e.g. `/dev/sdX`):

```bash
lsblk -o NAME,SIZE,LOG-SEC,PHY-SEC,TYPE,MODEL
```

---

## Step 2: Inspect GPT & Dry-Run Install Plan (`--dry-run`)

Always inspect the live 4K GPT first (safe, read-only):

```bash
python3 -B scripts/linux/install_woa_pipa.py \
  --device /dev/sdX \
  --mode inspect-only
```

Preview partitioning + Windows installation without writing anything:

- **Single-OS Windows (`replace-userdata`, removes Android `userdata`):**
  ```bash
  python3 -B scripts/linux/install_woa_pipa.py \
    --device /dev/sdX \
    --mode replace-userdata \
    --esp-mib 1024 \
    --wim /path/to/install_pro.wim
  ```
- **Dual-boot Android + Windows (`split-userdata`, keeps shrunk `userdata` + adds `esp` + `win`):**
  > **Warning:** `--mode split-userdata` updates the GPT entry boundaries only; shrink or reformat Android's `userdata` filesystem in recovery before booting Android again.
  ```bash
  python3 -B scripts/linux/install_woa_pipa.py \
    --device /dev/sdX \
    --mode split-userdata \
    --esp-mib 1024 \
    --win-size 96G \
    --wim /path/to/install_pro.wim
  ```
- **Reinstall onto existing `esp` + `win` partitions (`reuse-existing`):**
  ```bash
  python3 -B scripts/linux/install_woa_pipa.py \
    --device /dev/sdX \
    --mode reuse-existing \
    --wim /path/to/install_pro.wim
  ```

---

## Step 3: Execute Installation (`--apply`)

Once the `--dry-run` layout matches your tablet variant (`128GB`, `256GB`, or `512GB`), run with `sudo` and `--apply` (plus optional driver/firmware paths):

```bash
sudo python3 -B scripts/linux/install_woa_pipa.py \
  --device /dev/sdX \
  --mode replace-userdata \
  --esp-mib 1024 \
  --wim /path/to/install_pro.wim \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --kona-drivers /path/to/kona_bsp/Drivers \
  --firmware-dir /path/to/pipa_firmware \
  --backup-gpt-dir /var/tmp/woa-pipa-gpt-backup \
  --apply
```

What `--apply` does:
1. Saves a pre-modification JSON backup of LBA 0 + Primary/Backup GPT headers and entries outside `woa-pipa/`.
2. Rewrites Primary + Backup 4K GPT headers and entries with recomputed CRC32 checksums (only if GPT layout changes), then reloads kernel partitions (`partprobe`).
3. Formats `esp` as 4K FAT32 (`mkfs.vfat -F 32 -S 4096 -s 1 -n ESP`) and `win` as 4K NTFS (`mkntfs -f -s 4096 -c 4096 -L Windows`).
4. Applies the Windows 11 Pro ARM64 WIM image via `wimlib-imagex apply`.
5. Copies `Windows\Boot\EFI\*` to `EFI\Microsoft\Boot\` and `EFI\Boot\bootaa64.efi`, and generates `EFI\Microsoft\Boot\BCD` (using `BCD-Template` + `hivexregedit` when available, or the built-in pure-Python `REGF` hive generator) with `testsigning`, `nointegritychecks`, `recoveryenabled=no`, and `IgnoreAllFailures` configured.
6. Calls `stage_drivers_offline.py` to stage drivers, firmware blobs, and `unattend.xml` (`offlineServicing` `Microsoft-Windows-PnpCustomizationsNonWinPE` `DriverPaths` + `specialize`/`oobeSystem`).

---

## Step 4: Standalone Offline Driver / GPU / Type-C / Wi-Fi / Audio / Firmware Staging

You can run `stage_drivers_offline.py` independently against any mounted Windows partition:

- **GPU Stage 3 (`--gpu-stage deps`) & Stage 5 (`--gpu-stage gpu`)**:
  - In **both** `deps` and `gpu` stages, `stage_drivers_offline.py` automatically stages `pipagpu.sys`, `a650_zap.{mdt,b00,b01,b02}` (from `--firmware-dir/gpu` or fallback `--staged-dir/gpu_zap_fw`), boot-start `Services\pipagpu` (`Start=0`, `REG_EXPAND_SZ` `ImagePath`, `ForceGxOn`), and the upgraded `C:\pipa-logs\dump_gpu.cmd` (`Run\PipaGpuLogs`).
  - Pass `--no-pipagpu` to omit `pipagpu.sys` / `a650_zap.*` / `Services\pipagpu`, or `--force-gx-on {0,1}` (default `0`) to toggle runtime GX GDSC power-on inside `pipagpu.sys`.
- **Audio (`--audio`)**:
  - Stages CI `pipaamp`, Kona `batch_audio.txt` INFs (`18_audio/`), Xiaomi-signed `staged_drivers/audio_pipa` (`25_audio_adsp_pipa/`), and `aw882xx_acf.bin` -> `Windows/System32/drivers/aw882xx_acf.bin`.
  - Configures `AudioKeepOn=1` (`--audio-keep-on {0,1}`), `TertTdmPinInit=1` (`--tert-tdm-pin-init {0,1}`) under `qcpep`/`qcpep_8480`, `EnableSpeakerAmp=1` (`--enable-speaker-amp {0,1}`) under `pipaamp` (plus `Enum\ACPI\PIPA8826\*\Device Parameters` when `--apply-offline-reg` runs), and `C:\woa_pipa_check\dump_audio.cmd` (`Run\PipaAudioLogs`).
  - When `--all` is passed, `--audio` is enabled automatically whenever `--staged-dir/audio_pipa` exists.
- **Type-C/Battery (`--typec-battery`) & Wi-Fi (`--wifi` / `--wifi-driver-dir`)**:
  - Choose between native `pipafg` (`--battery-driver pipafg`, default) or Kona `qcbattmngr` (`--battery-driver kona`). Pass `--kona-root` (which covers both `Drivers/` and `Extensions/`) when staging `--audio` or `--all`.

```bash
# 1. Dry-run preview: GPU Stage 3 (_DEP + boot-start pipagpu) + Wi-Fi
python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --staged-dir /path/to/staged_drivers \
  --kona-root /path/to/kona_bsp \
  --firmware-dir /path/to/pipa_firmware \
  --gpu-stage deps \
  --wifi

# 2. Apply Stage 5 GPU + pipagpu (ForceGxOn=0) with offline registry merge
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --staged-dir /path/to/staged_drivers \
  --kona-root /path/to/kona_bsp \
  --firmware-dir /path/to/pipa_firmware \
  --gpu-stage gpu \
  --force-gx-on 0 \
  --apply-offline-reg \
  --apply

# 3. Apply GPU Stage 3 WITHOUT pipagpu (for isolated _DEP regression testing)
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --staged-dir /path/to/staged_drivers \
  --kona-root /path/to/kona_bsp \
  --gpu-stage deps \
  --no-pipagpu \
  --apply-offline-reg \
  --apply

# 4. Apply Phase 14 Audio only (ADSP + quad AW88261 amps + aw882xx_acf.bin)
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --staged-dir /path/to/staged_drivers \
  --kona-root /path/to/kona_bsp \
  --firmware-dir /path/to/pipa_firmware \
  --audio \
  --audio-keep-on 1 \
  --tert-tdm-pin-init 1 \
  --enable-speaker-amp 1 \
  --apply-offline-reg \
  --apply

# 5. Apply full stack (--all: Type-C/Battery + Wi-Fi + Stage 5 GPU + Audio when audio_pipa exists)
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --staged-dir /path/to/staged_drivers \
  --kona-root /path/to/kona_bsp \
  --firmware-dir /path/to/pipa_firmware \
  --all \
  --apply-offline-reg \
  --apply
```

Safety filters & defaults enforced automatically by `stage_drivers_offline.py`:
- Blocks `PPMSettings-8250Profiles.wd.ppkg` (and any `.ppkg`) from being staged.
- Skips incompatible Kona BSP packages (`qcspi8250`, `qcwlan8250`, `qcuart8250`, `qcbtfmuart8250`).
- Never stages raw Kona `Extensions/Subsystems/Audio/qcadsp8250.mbn` — `--audio` uses Xiaomi-signed `staged_drivers/audio_pipa` produced by [`scripts/prepare_pipa_audio_driver.py`](../prepare_pipa_audio_driver.py).
- Keeps `--force-gx-on` at `0` by default (GX GDSC stays collapsed until GMU/GPU RSC brings it up) and ensures `pipaamp` starts with a safe initial volume cap (`-12.0 dB` default in `pipaamp.sys`) unless overridden.
- Automatically avoids duplicate Windows battery devices by skipping Kona `qcbattmngr8250`/`qcbattminiclass8250` under default `--battery-driver pipafg` (or omitting `pipafg` + setting `pipapwr\DisableBatteryChild=1` under `--battery-driver kona`).
- Rejects AMD64-only `.inf` packages when staging `--wifi-driver-dir` / `staged_drivers/qca6390_wifi_arm64`.
- Backs up existing `unattend.xml` (and `System32\config` when `--apply-offline-reg` is used) before editing.
