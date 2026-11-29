# Wi-Fi Bring-up Guide (QCA6390 over PCIe0) on Xiaomi Pad 6 (`pipa`) — Phase 13

This guide documents the end-to-end architecture for bringing up **Wi-Fi 6 (`Qualcomm QCA6390` — `PCI\VEN_17CB&DEV_1101`)** over **PCIe0** on **Xiaomi Pad 6 (`pipa` — SM8250-AC)** running **Windows 11 ARM64**, covering UEFI (`PcieInitDxe`), ACPI (`DSDT`/`IORT`/`MCFG`), `QualcommPEP`, `pipapwr`, driver staging, and live diagnostics.

---

## 0. Hardware & Software Stack on `pipa`

| Layer / Component | Technical Details on `pipa` (`SM8250`) | Source / Reference |
|---|---|---|
| **Radio & Bus** | Qualcomm QCA6390 / FastConnect 6800 on **PCIe0** (`PCI\VEN_17CB&DEV_1101`), AXI window `0x60000000` (32 MB), `PARF 0x01C00000`, `QMP PHY 0x01C06000` | `ref_linux/sm8250-xiaomi-pipa-pipamainline.dts` |
| **Control GPIOs (TLMM North)** | `WLAN_EN = GPIO 20` (active high), `PERST# = GPIO 79`, `CLKREQ# = GPIO 80` (`func pci_e0`), `WAKE# = GPIO 81` | `uefi/PcieInitDxe/PcieInitDxe.c`, `drivers/pipapwr/pipapwr.c` |
| **PMIC RPMh Rails** | PHY: `LDO5_A (0.88 V)`, `LDO9_A (1.20 V)`; QCA6390 PMU: `LDO16_A (3.024 V vddasd)`, `SMPS4_A (1.8 V)`, `SMPS5_A (1.9 V)`, `SMPS6_A (0.95 V)`, `SMPS8_C (1.35 V)` | `drivers/qualcommpep/QualcommPEP/Framework/PEP/8250/src/hw_win.c` |
| **UEFI Bring-up** | Drives `BT_EN` (`GPIO 21`) & `WLAN_EN` (`GPIO 20`), `pcie_0_gdsc`, 10 GCC clocks, `QMP Gen3x1 PHY`, `PARF_SLV_ADDR_SPACE_SIZE_V2` (`0x80000000`) & `PARF_ECAM_BASE`, `DWC RC/iATU` (`50 ms` boot settle + `2 s` link poll); dynamically installs **Segment-0-only** `MCFG` at `Step >= 6` and stores `PipaPcieStatus` | `uefi/PcieInitDxe/PcieInitDxe.c`, `uefi/patches/0004-pipa-memmap-pcie0.patch` |
| **ACPI (`DSDT`/`IORT`/`MCFG`)** | `KonaPkg` `AcpiTableUpdateLib` sets `PRP0=1` (`PCI0._STA=0x0F`); `--pipa-pcie` repoints `PCI0._DEP` `QPPX -> PEP0`, sets **`PCI0._CCA = 0`** (non-coherent DMA on PCIe0, keeping `PCI1._CCA = 1`), and remaps PEP `gpio36 -> gpio80`; `--pcie-nopep` renames `PCI0` PEP entries to `PCIZ`; static `MCFG.aml` omitted | `acpi/make_pipa_k.py`, `acpi/pipa_k/AcpiTables.inf` |
| **QualcommPEP (`qcpep.sys`)** | `PcieKeepOn=1` protects `pcie_0_gdsc` & `gcc_pcie_0_*` clocks and votes HPM for `LDO5_A (880 mV)` + `LDO9_A (1200 mV)`; `WcnVoteLdo16a=1` votes HPM for `LDO16_A (3024 mV)` | `hw_win.c`, `acpi_resources.c` |
| **Power & SMMU Helper (`pipapwr.sys`)** | Maps PCIe0 APPS SMMU Stream IDs (`0x1C00` / `0x1C01`) to a free `S1_TRANS_S2_BYPASS` context bank (preventing DMA faults/CPU stalls), drives `GPIO 20`/`21` (`WLAN_EN`/`BT_EN`), and runs QCA BT transport (`WAKE_ACK` in RX DPC + H4 SCO) | `drivers/pipapwr/pipapwr.c` |
| **Windows ARM64 Driver** | `Qualcomm Communications Inc. - Net - 1.0.1760.20` (`qcwlan6800sc8180.inf` / `qcwlan6800sc81.sys` `0xAA64` + `wlanfw20.mbn` + `m3.bin` + `bdwlan.*`) | Outside repo under `../staged_drivers/qca6390_wifi_arm64/` |

---

## 1. Obtaining & Validating the QCA6390 ARM64 Driver (Outside Repo)

> **Binary Policy:** Never place `.cab`, `.sys`, `.cat`, `.mbn`, `.tlv`, or `.bin` files inside `woa-pipa/`. Keep all third-party driver packages strictly outside the repository under `staged_drivers/qca6390_wifi_arm64/`.

The WHQL-signed **ARM64** package matching **`PCI\VEN_17CB&DEV_1101`** from Microsoft Update Catalog is:
- **Title / Version:** `Qualcomm Communications Inc. - Net - 1.0.1760.20` (`07/05/2022`)
- **Catalog Update ID:** `b31a442b-3d08-428a-8c34-33008f9b1d76`
- **Contents:** `qcwlan6800sc8180.inf`, `qcwlan6800sc81.cat`, `qcwlan6800sc81.sys` (verified PE machine `0xAA64` / ARM64), `wlanfw20.mbn`, `m3.bin`, `bdwlan.elf`, `bdwlan.e11`..`bdwlan.e18`.
- **Compatibility Warnings:**
  - **Never use** `kona_bsp\Drivers\WLAN\qcwlan8250.inf` — it targets integrated SNOC `WCN399x` (`\_SB.AMSS.QWLN`), not PCIe QCA6390. Both `stage_drivers_offline.py` and `phase13_wifi.ps1` reject it automatically.
  - **Do not use** `qcwlan8280.inf` (`1.0.3451.5100` / Update ID `3168a2e8`) — it only lists `DEV_1103` (`WCN6855`), not `DEV_1101` (`QCA6390`).
  - **Hardware ID Note:** `qcwlan6800sc8180.inf` matches:
    `PCI\VEN_17CB&DEV_1101&SUBSYS_010817CB&REV_00` and `REV_01` (`PnpLockDown = 1`).
    On first boot with `Mu-pipa-pcie-dbg.img`, inspect `wifi_reg_pci.txt` to check the exact `SUBSYS` fused in `pipa`'s QCA6390 OTP if PnP leaves it with `Code 28`.

---

## 2. Offline Staging & Configuration

### Option A: Linux Host (`stage_drivers_offline.py`)
Use `--wifi` (or `--all` to stage GPU + Type-C/Battery + Wi-Fi together, or `--wifi-driver-dir <path>` to point at a custom folder):

```bash
# Dry-run preview
python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/ci_artifacts \
  --staged-dir /path/to/staged_drivers \
  --wifi

# Apply + offline registry merge
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/ci_artifacts \
  --staged-dir /path/to/staged_drivers \
  --wifi \
  --apply-offline-reg \
  --apply
```

### Option B: Windows Host (`phase13_wifi.ps1`)
Enter **UEFI Mass Storage** mode on the tablet (`Mu-pipa-qpep8250.img` + **Vol Down**, or `Mu-pipa-automsc.img`):

```bat
:: Recommended: validates ARM64 INF, injects driver via DISM, configures PcieKeepOn=1 & WcnVoteLdo16a=1, stages diagnostics
scripts\windows\RUN_PHASE13_WIFI.bat

:: Pull logs from C:\woa_pipa_check\ back to PC after booting Windows on tablet
scripts\windows\RUN_PHASE13_WIFI.bat -Mode Dump -NoPause
```

Offline registry parameters configured:
- `HKLM\SYSTEM\ControlSet001\Services\qcpep_8480\Parameters` and `qcpep\Parameters`:
  - `PcieKeepOn = 1`
  - `WcnVoteLdo16a = 1`
- Diagnostic scripts copied to `C:\woa_pipa_check\`: `read_pcie_status.ps1` and `dump_wifi.cmd` (registered under `SOFTWARE\Microsoft\Windows\CurrentVersion\Run\PipaWifiLogs`).

---

## 3. Test Boot & Hardware Verification on Tablet

1. Temporarily boot the PCIe debug (or main updated) UEFI image (always `fastboot boot`, never `fastboot flash` first):
   ```bat
   fastboot boot Mu-pipa-pcie-dbg.img
   ```
   *(Make sure the installed `qcpep.sys` comes from the build that includes active `LDO5_A`, `LDO9_A`, and `LDO16_A` votes.)*
2. Inside Windows, open an elevated PowerShell prompt and run:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\woa_pipa_check\read_pcie_status.ps1 -OutFile C:\woa_pipa_check\wifi_pcie_status.txt
   ```
   Or execute `C:\woa_pipa_check\dump_wifi.cmd`.

---

## 4. Decoding `PipaPcieStatus` & Troubleshooting

`read_pcie_status.ps1` reads the UEFI runtime variable `PipaPcieStatus` (`GUID {7a5c3e10-6390-4c1f-9a2b-506970610001}`):

| Field | Expected Success Value | Failure Meaning & Next Check |
|---|---|---|
| `Step` | **`7`** (Link active, Bus 1 read succeeded, Segment-0 `MCFG` installed) | `Step <= 2`: inspect `ClockErrors`; `Step 4`: `PhyStatus BIT6=1` (`L5A`/`L9A` unpowered in XBL or PHY init stalled); `Step 5`: LTSSM never reached `DL_Active` (verify `WLAN_EN GPIO 20`, `PERST# GPIO 79`, `CLKREQ# GPIO 80`). |
| `PhyStatus` | `BIT6 = 0` (`PHY READY`) | `BIT6 = 1`: QMP PHY failed to lock (`L5A 0.88 V` / `L9A 1.2 V` or PHY clock failure). |
| `LinkStatus` | `BIT29 = 1` (`DL_Active=True`) | `DL_Active=False`: link training did not complete after `PERST#` release. |
| `Ltssm` | `Ltssm & 0x3F == 0x11` (`L0`) | Other states (`0x00..0x0F`) indicate LTSSM stalled prior to `L0`. |
| `Bus1Id` | **`0x110117CB`** (`VID=0x17CB, DID=0x1101`) | `0xFFFFFFFF`: QCA6390 config read timed out (`iATU CFG0`). |
| `ClockErrors` | **`0x00000000`** | `BIT30`: `pcie_0_gdsc` failure; `BIT16`: `gcc_pcie_0_cfg_ahb_clk` failure; lower bits: `gcc_pcie_0_*` branch clocks. |

### Windows Runtime Issues to Watch For
1. **`PCI\VEN_17CB&DEV_1101` enumerates but fails with `Code 10` / `Code 43` or DMA/SMMU Fault:**
   - Both root causes verified on real `pipa` hardware (`nishant713/woa-pipa-v2` `4100238` & `5db8f70`) are now built in: `make_pipa_k.py --pipa-pcie` sets `PCI0._CCA = 0`, and `pipapwr.sys` (`SmmuMapPcie()`) maps PCIe0 Stream IDs `0x1C00` (root port) and `0x1C01` (Bus 1 Dev 0) to an APPS SMMU `S1_TRANS_S2_BYPASS` context bank (`M=0`).
   - Verify in Device Manager / KD logs that `pipapwr.sys` loaded (`smmu: sid 1c01 -> smr...`) and that you are booting an updated `pipa_k-DSDT.aml` / UEFI image containing `PCI0._CCA = 0`.
2. **Device shows `Code 28` (No driver installed) despite `17CB:1101` present:**
   - Inspect `C:\woa_pipa_check\wifi_reg_pci.txt` to see the exact `SUBSYS_xxxxxxxx` ID exposed by `pipa`'s QCA6390 OTP vs `SUBSYS_010817CB` in `qcwlan6800sc8180.inf`.
3. **Adapter drops off the bus shortly after boot:**
   - Ensure the running `qcpep.sys` includes active `PPP_RESOURCE_ID_LDO5_A`, `PPP_RESOURCE_ID_LDO9_A`, and `PPP_RESOURCE_ID_LDO16_A` votes with `PcieKeepOn=1` and `WcnVoteLdo16a=1`.
4. **Connected with weak RF signal or missing/generic MAC address:**
   - Stock Xiaomi Pad 6 calibration (`bdwlan`) or `wlan_mac.bin` from `persist` may be needed if the generic Qualcomm board data does not match `pipa`'s RF front-end.
