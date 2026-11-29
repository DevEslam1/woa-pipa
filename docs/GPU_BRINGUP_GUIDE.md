# Adreno 650 GPU & Display Bring-up Guide on Xiaomi Pad 6 (`pipa`) — Phases 3, 4 & 5

This step-by-step guide explains how to prepare, stage, and verify the full graphics stack (**Adreno 650 / Display MDSS / Venus**) on the **Xiaomi Pad 6 (`pipa` — SM8250-AC)** safely using **`fastboot boot`** without permanently flashing test UEFI images over stock boot.

---

## 0. Mandatory Safety Rules Before Starting

1. **Never `fastboot flash` a test UEFI image** before full verification — always use:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
   That way a simple reboot restores the prior boot image if any driver fails or hangs.
2. **When entering UEFI Mass Storage mode** (hold **Vol Down** at the Silicium boot screen, or boot `Mu-pipa-automsc.img`):
   - If Windows shows a popup asking to **Initialize Disk** or format/repair a drive, **click Cancel immediately**.
3. **Automatic Backup & Recovery**:
   - `phase11_gpu_stack.ps1` performs the same 4K GPT disk/partition validation checks as `phase5_drivers.ps1` and snapshots the full `Windows\System32\config` hive directory before making edits, saving its path in `LAST_CONFIG_SNAPSHOT.txt`.
   - If boot fails after driver changes, enter UEFI Mass Storage mode and run:
     ```bat
     scripts\windows\RUN_PHASE5_UNDO2.bat
     ```
4. **Never commit proprietary binaries** (`.sys`, `.mbn`, `.bin`, `.cat`, `.pfx`, or Kona `.inf` files) inside `woa-pipa/`. Keep all staged binaries outside the repository under `staged_drivers/`.

---

## 1. Downloading GitHub Actions CI Artifacts

After pushing or running the CI workflows, download the latest artifacts from successful runs:

1. **`pipa-uefi-images`** (from `.github/workflows/build-uefi.yml`):
   - Contains `Mu-pipa-qpep8250.img`, `Mu-pipa-pcie-dbg.img`, `Mu-pipa-automsc.img` (or `Mu-pipa-RELEASE.img` / `Mu-pipa-DEBUG.img`), and `pipa_k-DSDT.aml`.
   - Built with `--pipa-gpu` in `acpi/make_pipa_k.py` to patch `GPU0._CRS` physical bases (`0x03D00000` / `0x03D60000` / `0x03D90000` / `0x0B290000` / `0x0B490000`) and protect touch pins `GPIO 8..11` / `GPIO 36` from PEP `TLMMGPIO` toggling (remapping to `GPIO 66` `sde_te`).
2. **`pipa-drivers-arm64`** (from `.github/workflows/qcpep8250-arm64.yml`):
   - Contains the CI-built, test-signed ARM64 driver packages:
     * `qcpep8250/` (`qcpep.sys`, `qcpep8250.inf`, `qcpep.cat`) — includes SM8250 Adreno KMD bandwidth route BCMs (`ACV`, `MC0`, `SH0`, `CN0` in `bus.c`), internal IOCTL routing (`EvtIoInternalDeviceControl`), `IOCTL_PEP_VENDOR_88882098` `{1, 0}` response, and `GPU0` F-state `FOOTSWITCH`/`CLOCK` bypass gated on `GpuDisplayKeepOn` (`1` = keep GPU/MDSS transitions blocked during adapter start; `0` = let PEP manage `GPU0` normally in Stage 5b).
     * `ktz8866/` (`ktz8866.sys`, `ktz8866.inf`, `ktz8866.cat`)
     * `nt36532spi/`, `pipapwr/`, `pipabt/`, `pipausbc/`, `pipabatt/`, `pipafg/`
     * `pipagpu/` (`pipagpu.sys`, standalone signed boot-start WDM helper ported from `woa-pipa-v2`: powers Adreno CX domain, CX branch clocks, 200 MHz GMU clock, sets `FAL10` veto + `GMU_GENERAL_7=1`, and runs SCM `PAS_INIT_IMAGE`/`PAS_MEM_SETUP` to stage `a650_zap.{mdt,b00..b02}` from `System32\drivers\`).
     * Test signing certificates `pipa_test_cert.cer` and `pipa_test_cert.pfx` (default PFX password: `pipa`).

Download via the GitHub web UI or GitHub CLI:

```bash
# Example download via gh CLI into artifacts/ under your workspace
gh run download --name pipa-uefi-images --dir artifacts/pipa-uefi-images
gh run download --name pipa-drivers-arm64 --dir artifacts/pipa-drivers-arm64
```

> **Note:** On the Windows host running deployment scripts, place `pipa-drivers-arm64` under `artifacts\pipa-drivers-arm64\` (or pass its location via `-ArtifactsDir`).

---

## 2. Preparing the GPU Package & Dependencies Locally (`prepare_pipa_gpu_driver.py`)

On Linux (where `pipa_firmware/` and `kona_bsp/` live alongside `woa-pipa/`):

```bash
cd /run/media/eslam/linux/woa/woa-pipa
python3 -B scripts/prepare_pipa_gpu_driver.py \
  --woa-root /run/media/eslam/linux/woa \
  --fw-dir pipa_firmware \
  --kona-root kona_bsp \
  --out-dir staged_drivers
```

What the script does:
1. Squashes Xiaomi signed firmware segments using `scripts/pil_squash.py` and verifies ELF integrity (`validate_elf`):
   - `pipa_firmware/gpu/a650_zap.mdt` (+ `.b00..b02`) -> `staged_drivers/qcdx8250_pipa/qcdxkmsuc8250.mbn`, checking **SHA-256** against `a650_zap.elf`.
   - `pipa_firmware/video/venus.mdt` (+ `.b00..b19`) -> `staged_drivers/qcdx8250_pipa/qcvss8250.mbn`.
2. Copies the graphics driver from `kona_bsp/Drivers/Graphics/DXKM` into `staged_drivers/qcdx8250_pipa/`, backing up the original `.mbn` files in `staged_drivers/kona_orig_mbn/`.
3. Generates inside `staged_drivers/qcdx8250_pipa/` only:
   - `pipa_panel_gop_handoff.reg`: Xiaomi Pad 6 panel geometry/refresh settings (`1800x2880` Dual-DSI 60/120/144 Hz) and `GpuDisplayKeepOn=1`.
   - `resign_qcdx8250_win.ps1`: Windows script to regenerate `qcdx8250.cat` with `Inf2Cat.exe` and test-sign it via `signtool.exe` using `pipa_test_cert.pfx` (**mandatory** because replacing `.mbn` firmware invalidates the original catalog hash).
4. Copies the 8 `_DEP` dependency driver folders from `kona_bsp/Drivers/` into `staged_drivers/gpu_deps_pipa/`:
   - `SOC/TrEE`, `SOC/System/CacheController`, `SOC/HexagonLoader`, `SOC/SMMU`, `SOC/IOMMU`, `SOC/ResetPower/ResetProtectionEnabler`, `SOC/System/SCM`, `Subsystems/CombinedSubsystem`.

Transfer or share `staged_drivers/qcdx8250_pipa/` and `staged_drivers/gpu_deps_pipa/` to the Windows host used for tablet deployment.

### Re-signing `qcdx8250.cat` on Windows (Before Phase 5)

If Windows SDK + WDK are installed on your Windows host, run manually (or let `RUN_PHASE11_STAGE4_GPU.bat` invoke it automatically):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "..\staged_drivers\qcdx8250_pipa\resign_qcdx8250_win.ps1" `
  -CertPfx "..\artifacts\pipa-drivers-arm64\pipa_test_cert.pfx"
```

---

## 3. Stage 3: Injecting & Testing `_DEP` Dependencies + `qcpep8250` + `ktz8866`

Verify the dependency stack first **without** the full GPU driver to rule out early BSODs (`0x14B` / `0x14E`) or system hangs:

1. Put the tablet into **UEFI Mass Storage** mode (`Vol Down` at the Silicium screen).
2. Run as Administrator on Windows:
   ```bat
   scripts\windows\RUN_PHASE11_STAGE3_DEPS.bat
   ```
   This invokes `phase11_gpu_stack.ps1 -Stage Deps` and:
   - Takes a full snapshot of `System32\config` and records its path in `LAST_CONFIG_SNAPSHOT.txt`.
   - Imports `pipa_test_cert.cer` into offline `AuthRoot` and `TrustedPublisher` stores (`SOFTWARE` hive).
   - Injects `scripts/windows/batch_gpu_deps.txt` drivers via `DISM`.
   - Injects CI-signed `qcpep8250` and `ktz8866`.
   - Configures `CrashControl` (`AutoReboot=0`) and sets `GpuDisplayKeepOn=1` under `Services\qcpep\Parameters` (and `qcpep_8480\Parameters`).
   - Sets reinstall flag (`ConfigFlags=0x20`) on `QCOM2576`, `QCOM258C`, `QCOM251B`, `QCOM2509`, `QCOM259B` (plus `QCOM2519`, `PIPA8866`).
   - Unloads registry hives and cleans up temporary drive-letter mappings safely.
3. Exit Mass Storage (`Vol Up`), enter fastboot, and test boot the UEFI image:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. Verify:
   - Windows reaches the desktop cleanly without bugchecks.
   - UEFI GOP display, touch (`nt36532spi`), Bluetooth (`pipapwr`), and backlight (`ktz8866`) keep working.

---

## 4. Enabling KDNET & Connecting WinDbg (`pipa_gpu_watch.txt`)

To monitor driver loading and inspect GPUCC/DISPCC/SMMU registers live before enabling graphics:

1. Enter **UEFI Mass Storage** and run:
   ```bat
   scripts\windows\RUN_PHASE9_KD_ON.bat
   ```
   (Disable later with `scripts\windows\RUN_PHASE9_KD_OFF.bat`).
2. On the Windows host, open **WinDbg**:
   - **File -> Attach to kernel -> Net**
   - Port: `50000` | Key: `1.2.3.4` | Enable **Break on connection**.
3. Boot the tablet via:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. At initial breakpoint (`brk`) in WinDbg, execute:
   ```text
   $$< C:\path\to\woa-pipa\debug\windbg\pipa_gpu_watch.txt
   ```
   The script automatically:
   - Enables `IHVDRIVER` output: `ed nt!Kd_IHVDRIVER_Mask 0xf`
   - Places module-load breakpoints on `qcpep.sys`, `qcpil8250.sys`, `qcsmmu8250.sys`, `qcdxkm8250.sys` (and other `_DEP` modules).
   - Provides physical register inspection shortcuts (once clocks are active):
     ```text
     !dd [uc] 0x3d90000 L20   $$ GPUCC (cx_gdsc=+0x106c, gpu_cc_cx_gmu_clk=+0x1098, cxo=+0x109c)
     !dd [uc] 0xaf00000 L20   $$ DISPCC (mdss_mdp=+0x200c, mdss_core_gdsc=+0x3000)
     !dd [uc] 0x3da0000 L20   $$ KGSL SMMU (MMU1)
     ```

---

## 5. Stage 5a: Enabling 3D GPU / GMU with `GpuDisplayKeepOn=1`

After Stage 3 passes and KDNET is connected (keep KDNET active for first GPU boot):

1. Put the tablet into **UEFI Mass Storage**.
2. Run as Administrator on Windows:
   ```bat
   scripts\windows\RUN_PHASE11_STAGE4_GPU.bat
   ```
   (Equivalent to `phase11_gpu_stack.ps1 -Stage Gpu -DisplayKeepOn 1`):
   - Verifies `qcdx8250.cat` is re-signed (or runs `resign_qcdx8250_win.ps1` automatically if WDK is present).
   - Imports `pipa_test_cert.cer` into `AuthRoot` and `TrustedPublisher`.
   - Applies `pipa_panel_gop_handoff.reg` with `GpuDisplayKeepOn=1` (prevents `disp_cc_mdss_*` clocks and `mdss_core_gdsc` from collapsing during early D3/F-state transitions).
   - Sets `ConfigFlags=0x20` on `QCOM253A` (`\_SB.GPU0`).
   - Installs `C:\pipa-logs\dump_gpu.cmd` under `Run` to capture `pnputil` and `dxdiag /t C:\pipa-logs\dxdiag.txt` on logon.
   - Injects `staged_drivers\qcdx8250_pipa\qcdx8250.inf` via `DISM`.
   - When using the `woa-pipa-v2` boot-start GPU helper (`pipagpu.sys`), ensure `pipagpu.sys` and `pipa_firmware/gpu/a650_zap.{mdt,b00..b02}` are copied to `C:\Windows\System32\drivers\` (done automatically by `scripts/linux/stage_drivers_offline.py --gpu-stage gpu` / `--all`), and register it when ready for Adreno bring-up:
     ```bat
     sc create pipagpu type= kernel start= boot error= normal binPath= System32\drivers\pipagpu.sys
     ```
3. Exit Mass Storage and boot:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. Watch WinDbg and verify after logon:
   - No black screen and no Code 43 / Code 10 in **Device Manager** (`Display adapters`).
   - Logs inside `C:\pipa-logs\`:
     * `gpu-display-devices.txt`
     * `gpu-problem-devices.txt`
     * `dxdiag.txt` (verify Adreno adapter is active with Direct3D / OpenCL / Vulkan).

---

## 6. Stage 5b: Testing `GpuDisplayKeepOn=0`, 120Hz/144Hz Refresh Rates & Display Power Off (`ktz8866`)

Once Stage 5a display output is stable:

1. **Disable the display clock keep-on lock (`GpuDisplayKeepOn=0`)**:
   - Enter **UEFI Mass Storage** and run:
     ```bat
     scripts\windows\RUN_PHASE11_STAGE4_GPU.bat -DisplayKeepOn 0
     ```
   - Boot with `fastboot boot Mu-pipa-RELEASE.img` and confirm `qcpep` manages `mdss_core_gdsc`, `disp_cc_mdss_*`, and `GPU0` F-state `FOOTSWITCH`/`CLOCK` transitions cleanly (since `GpuDisplayKeepOn=0` disables both the display clock lock and the `GPU0` bypass in `hw_backend_core.c`) without black screens or hangs.
2. **Test Refresh Rates (`60 / 120 / 144 Hz`)**:
   - Open Windows **Settings -> System -> Display -> Advanced display**.
   - Switch between `60 Hz`, `120 Hz`, and `144 Hz` and check for image stability without flicker or corruption (DSC Dual-DSI).
3. **Test Display Sleep / Backlight Control via `ktz8866`**:
   - Press the power button to turn off the display (or wait for Windows display timeout):
     * `ktz8866.sys` should receive `GUID_CONSOLE_DISPLAY_STATE` (`0` = `PowerMonitorOff`), switch off backlight cleanly, restore saved brightness on wake (`1` = `PowerMonitorOn`), and dim smoothly (`2` = `PowerMonitorDim`).
   - Brightness can also be exercised programmatically via `\\.\PipaBacklight` (or registry value `Brightness` `0..2047`) while checking that `NT36532` touch keeps stable panel bias (`LCM_POS`/`LCM_NEG`) across backlight-off transitions.
4. **Once verification is complete**:
   - Disable KDNET via `scripts\windows\RUN_PHASE9_KD_OFF.bat` for faster daily boot times.
