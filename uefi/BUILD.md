# Building the pipa UEFI

```bash
git clone --recursive https://github.com/Project-Silicium/Mu-Silicium.git
cd Mu-Silicium            # tested at fb4efb37b4ac289ce83ad94c7acb73defb87955c (2026-11-12)
git apply /path/to/woa-pipa/uefi/patches/*.patch

# Custom pipa DXE drivers (PCIe0 bring-up + optional AutoMassStorageDxe)
mkdir -p Platforms/Xiaomi/pipaPkg/Drivers/PcieInitDxe
cp -r /path/to/woa-pipa/uefi/PcieInitDxe/* Platforms/Xiaomi/pipaPkg/Drivers/PcieInitDxe/
mkdir -p Platforms/Xiaomi/pipaPkg/Drivers/AutoMassStorageDxe
cp -r /path/to/woa-pipa/uefi/AutoMassStorageDxe/* Platforms/Xiaomi/pipaPkg/Drivers/AutoMassStorageDxe/

# Kona-ID ACPI (pipa_k)
mkdir -p Silicium-ACPI/Platforms/Xiaomi/pipa_k
python3 -B /path/to/woa-pipa/acpi/make_pipa_k.py \
    Silicium-ACPI/Platforms/Xiaomi/pipa/DSDT.aml Silicium-ACPI/Platforms/Xiaomi/pipa_k/DSDT.aml \
    --ufs-rails --ufs-dep-scm --pkg-fix --qpep-crs \
    --pipa-qup --pipa-i2c15 --pipa-bklt --pipa-spi4 \
    --pipa-bt --pipa-btpwr --pipa-bt-own --pipa-wpwr \
    --pipa-gpu --pipa-pcie --pcie-nopep \
    --pipa-battery --pipa-typec
cp /path/to/woa-pipa/acpi/pipa_k/AcpiTables.inf Silicium-ACPI/Platforms/Xiaomi/pipa_k/

# Build RELEASE (Mu-pipa-qpep8250.img) or DEBUG (Mu-pipa-pcie-dbg.img)
python3 build_uefi.py -d pipa -r RELEASE -c   # or -r DEBUG for on-screen PcieInit/DXE boot logs
fastboot boot Mu-pipa.img                     # temporary boot, nothing is flashed

# Optional: build AutoMassStorageDxe image (Mu-pipa-automsc.img)
sed -i 's/^\([[:space:]]*AUTO_MASS_STORAGE[[:space:]]*=[[:space:]]*\)0/\11/' Platforms/Xiaomi/pipaPkg/pipa.dsc
python3 build_uefi.py -d pipa -r RELEASE -c
```

Silicium-ACPI tested at `8c4cdc43abf23cffdeb588621126253bb2c559da`.

## UEFI image variants (CI `pipa-uefi-images` artifact)

[`.github/workflows/build-uefi.yml`](../.github/workflows/build-uefi.yml) builds all three UEFI variants, `pipa_k-DSDT.aml`, `MD5SUMS.txt`, and `SHA256SUMS.txt`:

| Image | Build Target | `AUTO_MASS_STORAGE` | Purpose |
|---|---|---|---|
| `Mu-pipa-qpep8250.img` | `RELEASE` | `0` | Standard Windows 11 ARM64 boot image (`QualcommPEP`, Adreno 650 GPU, BT, Touch, Backlight, `PcieInitDxe` + `--pcie-nopep`). |
| `Mu-pipa-pcie-dbg.img` | `DEBUG` | `0` | Diagnostic build with on-screen framebuffer `DEBUG` logs (`PcieInit:` step/PHY/LTSSM/Bus1 ID/clock status + DXE trace) and `PipaPcieStatus` UEFI variable. |
| `Mu-pipa-automsc.img` | `RELEASE` | `1` | Diagnostic/installer image with `AutoMassStorageDxe` enabled; automatically exports UFS LUN0 over USB Mass Storage on `ReadyToBoot` (green screen; press **Volume Up** to stop USB and cold reset). Never boots an OS. |

## Patch series (`uefi/patches/`)

Apply in order (`git apply uefi/patches/*.patch`):

1. `0001-pipa-fix-boot-ram-manager.patch`: Loads `RamManagerDxe` right after `SmemDxe` in `APRIORI.inc` and reserves `QTEE`/`TZApps`/`CPU Vectors` in `MemoryMapLib.c`.
2. `0002-pipa-pcie-init-dxe.patch`: Adds `PcieInitDxe` to `pipa.dsc` / `pipa.fdf` and switches the ACPI table package to `pipa_k/AcpiTables.inf`.
3. `0004-pipa-memmap-pcie0.patch`: Maps `PCIE_0_PARF_PHY` (`0x01C00000`), `PCIE_0_AXI` (`0x60000000`, 32 MB), and SM8250 `GPU`/`VIDEO_SS`/`MDSS_DISP_CC` MMIO ranges in `MemoryMapLib.c`.
4. `0005-pipa-automsc-dxe.patch`: Adds the `AUTO_MASS_STORAGE` (`0` by default) build switch for `AutoMassStorageDxe` in `pipa.dsc` / `pipa.fdf`.

## Why `0001-pipa-fix-boot-ram-manager.patch` is needed
Upstream commit `8c321aab` ("Update RamManagerDxe", 2026-05-21) moved the RAM manager out of
pipa's APRIORI list. Qualcomm's `TzDxe`/`ShmBridgeDxe` then run with only the 51 MB DXE heap,
fail with `Out of Resources` / translation faults, and the device shows a black screen and reboots.
The patch loads `RamManagerDxe` right after `SmemDxe` (RAM partitions come from SMEM), marks
the `QTEE`/`TZApps` TrustZone regions as reserved (as on alioth), and restores the `CPU Vectors`
region expected by `EnvDxe`.

Bisect: tags 2.3, v3.1, v3.2, v3.4 boot; `a72d7eb4`/`96615491` grey screen; `8c321aab`, v3.6,
v4.0, main black → main + patch boots Windows.

## PCIe0 / ACPI (`PcieInitDxe`, `AcpiTables.inf`, `make_pipa_k.py`)

- **`PcieInitDxe`** ([`uefi/PcieInitDxe/PcieInitDxe.c`](PcieInitDxe/PcieInitDxe.c)): Asserts `PERST#` (`gpio79`) low, drives QCA6390 `WLAN_EN` (`TLMM_NORTH` `gpio20`, pull-up, 16 mA) high with PMU settle delay (`>= 125 ms` total before releasing `PERST#`), initializes SM8250 PCIe0 clocks/GDSC/PARF/QMP PHY/DWC RC/iATU, trains the link, and installs a **Segment 0-only `MCFG`** (buses `0..1` at `0x60000000`) dynamically only if `DL_Active` comes up. (PM8150 `L5A` 0.88 V and `L9A` 1.2 V PHY rails remain active via XBL/RPMh `proxy-consumer-enable`; `QcomPkg` provides no PMIC regulator/NPA protocol header in `Mu-Silicium`.)
- **Static `MCFG.aml` removed from `acpi/pipa_k/AcpiTables.inf`**: `Kona/MCFG.aml` includes unpowered Segment 1 (`0x40000000`) and Segment 2 (`0x64000000`), which hang the NoC if `pci.sys` probes them. `AcpiTables.inf` keeps `IORT.aml` and `CSRT.aml` while leaving `MCFG` solely to `PcieInitDxe`.
- **`make_pipa_k.py` flags**:
  - Default (omit `--keep-uid`): Renames `QCOM05xx` -> `QCOM25xx`, `VEN_QCOM&DEV_05xx` -> `DEV_25xx`, sets `GIO0 _UID = 1`.
  - `--ufs-rails`, `--ufs-dep-scm`, `--pkg-fix`, `--qpep-crs`: UFS PMIC rails (`L17A`/`L6A`), UFS `_DEP` -> `SCM0`, fixes 8 PM8009 package counts, adds PEP0 RSC DRV2 + AOP MSGRAM memory resources.
  - `--ufs-nopep`: Optional experiment renaming `\_SB.UFS0` -> `\_SB.UFSZ` in PEP0 (not needed with `QualcommPEP`).
  - `--pipa-qup`, `--pipa-i2c15`, `--pipa-bklt`, `--pipa-spi4`: Configures `IC10` (`i2c11`), `I2C5` (`i2c15`), `\_SB.BKLT` (`PIPA8866`), and `SPI4` (touch `QCOM250F`).
  - `--pipa-bt`, `--pipa-btpwr`, `--pipa-bt-own`, `--pipa-wpwr`: Remaps BT UART6, swaps `BTH0` `LDO11_C -> LDO16_A`, parks `UR18`/`BTH0` (returning `UR18` IRQ to `0x269`), and appends `\_SB.WPWR` (`PIPA6390` owning IRQ `0x27F`).
  - `--pipa-pcie`: Repoints `PCI0._DEP` `QPPX -> PEP0` and remaps PEP0 `PCI0` `TLMMGPIO` `gpio36` (display DVDD) -> `gpio80` (`CLKREQ#`).
  - `--pcie-nopep`: Renames the 3 `PEP0` entries for `\_SB.PCI0` (`PEMC`/`PEMX`/`PEMH`) to `\_SB.PCIZ` so `QualcommPEP` does not power-collapse `pcie_0_gdsc` or PCIe0 clocks on D3.
  - `--pipa-gpu`: Fixes SM8250 `GPU0._CRS` bases and protects Touch SPI `GPIO 8-11` from PEP0 `GPU0` `DISPLAY`.
  - `--pipa-battery`: Updates `PMBT`/`BFCC` battery design parameters (`8840 mAh`, `34300 mWh`, `3400..4370 mV`), unparks/repurposes `I2C8` as `i2c16` (`QUP2 SE2 @ 0x888000`, GSIV `0x268`, `wrap2_s2`, `QUP_2`, `gpio48/49`), and appends `\_SB.CHG0` (`ACPI\PIPA2597` `bq2597x`/`sc8551` @ `0x66`, 400 kHz, IRQ TLMM `gpio68`).
  - `--pipa-typec`: Updates `UCP0`/`CON0` (source 5V/3A, sink 5V/3A + 5-9V/5A, DP Alt-Mode `0xFF01`/`0x1C46`), `PTCC` `LDO2_A` (3.1 V), and `CFSA` (`FSA04480` on `\_SB.I2C5` @ `0x42`, 400 kHz, `_STA = 0x0F`); verifies `URS0`; frees GSIV `0x269` on parked `UR18`; adds `\_SB.IC17` (`i2c17` `QUP2 SE3 @ 0x88C000`, GSIV `0x269`, `wrap2_s3`, `QUP_2`, `gpio52/53` in `PEP0.BSRC`) + `\_SB.REDR` (`ACPI\PIPA5169` `PS5169` @ `0x28`, 400 kHz).

## GPU / Display ACPI patches (`--pipa-gpu`)
Pass `--pipa-gpu` to `acpi/make_pipa_k.py` (enabled in `.github/workflows/build-uefi.yml`) when building `pipa_k/DSDT.aml` for Adreno 650 (`qcdx8250`) and `QualcommPEP` GPU/display bring-up:

- **Patched in `\_SB.GPU0._CRS` (`ABUF` and `BBUF`):** Silicium's `pipa` DSDT inherited SM8150/SC8180X GPU MMIO bases in `GPU0._CRS`. `--pipa-gpu` updates them in place to SM8250 bases (verified against `vendor_boot_01.dts`):
  - `0x02C00000` -> `0x03D00000` (KGSL 3D0, len `0x0003F010`, both `ABUF` and `BBUF`)
  - `0x02C60000` -> `0x03D60000` (GMU, len `0x0003F000`, both `ABUF` and `BBUF`)
  - `0x02C90000` -> `0x03D90000` (GPU_CC, len `0x00009000`, both `ABUF` and `BBUF`)
  - `0x0B280000` -> `0x0B290000` (GMU PDC cfg wrapper in `ABUF` matching `BBUF`, len `0x0000FFFF`)
  - `0x0B480000` -> `0x0B490000` (GMU PDC seq wrapper in `ABUF` matching `BBUF`, len `0x00010000`)
- **Patched in `\_SB.PEP0` (`G0MD`, `\_SB.GPU0` Component 0 `DISPLAY`):** Repoints the two `FSTATE 1` `ENTER`/`EXIT` `TLMMGPIO` entries from pin `0x08` (`GPIO 8`, which collides with Touch SPI `GPIO 8-11` used by `nt36532spi`) to `0x42` (`GPIO 66`, `pipa`'s `sde_te` / `mdp_vsync` pin per `vendor_boot_01.dts` `pmx_sde_te` and `sm8250-xiaomi-pipa-pipamainline.dts` `sde_te_active_sleep`), leaving `GPIO 8-11` and `GPIO 36` (display DVDD) untouched.
- **Verified already valid (not patched):**
  - `GPU0.RESI` (`AINF`/`BINF`): resource names (`MDP_REGS`, `DP_PHY_REGS`, `VSYNC_INTERRUPT`, `GFX_REGS`, `GFX_REG_CONT`, `GFX_INTERRUPT`, `GPU_PDC_SEQ_MEM`, `GPU_PDC_REGS`, `GPU_CC`, `GPU_RPMH_CPRF`, `VIDEO_REGS`, `VIDC_INTERRUPT`, `VIDC_WD_INTERRUPT`) already match `_CRS` order with no SM8150 addresses.
  - `GPU0.ENGS` (`EBUF`): engine topology (`GRAPHICS` Adreno6X with `ArmSmmuV2` V8L, `MDPBLT`, `ROTATOR`, `VIDEO`, `CRYPTO`), display list, and page-table descriptors already match SM8250.
  - `GPU0.PMCL` (`P004` / 670 MHz OPP): for `\_SB.SIDV >= 0x00020000` (populated at boot by `AcpiTableUpdateLib`), `P004` already provides the SM8250-AC `670 MHz` (`0x27EF6380`) top OPP matching `gpu-opp-table_v2/opp-670000000` in `vendor_boot_01.dts` (and `P003` provides up to `718 MHz` / `670 MHz` for specific `SOID`/`SIDT` bins).

## Restricted build environments
If gitlab.com or the Azure NuGet feed is blocked: init submodules shallowly and skip
`cmocka`/`subhook`, skip `--setup`, and disable the `mu_nasm` ext_dep (not used for AARCH64).
