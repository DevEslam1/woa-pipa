# Roadmap: Windows 11 ARM64 on Xiaomi Pad 6 (pipa)
_Last updated 2026-11-29._

| Phase | State |
|---|---|
| 0: Backups / ground truth | ✅ 113 partitions + GPTs MD5-verified (kept offline, not in this repo) |
| 1: UEFI from source | ✅ Upstream Mu-Silicium + RAM/PCIe0 (`PcieInitDxe` w/ `PARF_ECAM_BASE` + `BT_EN`/`WLAN_EN`) + Type-C/Battery patches; Segment-0 `MCFG` dynamically installed |
| 2: Windows install + first boot | ✅ Win11 Pro 22621, unattended; Windows (`phase*.ps1`) and Linux (`scripts/linux/install_woa_pipa.py`) installers |
| 3a: ACPI for drivers | ✅ `pipa_k` DSDT via `acpi/make_pipa_k.py` (`--pipa-gpu`, `--pipa-pcie` incl. `PCI0._CCA=0`, `--pcie-nopep`, `--pipa-battery`, `--pipa-typec`) |
| 3b: Kona BSP + Custom Drivers | ✅ `qcpep8250` (`qcpep.sys`), `ktz8866`, `nt36532spi` (ghost-contact & ESD fixed), `pipapwr` (SMMU `0x1C00`/`0x1C01` bypass + BT), `pipabt`, `pipausbc`, `pipabatt`, `pipafg`, `pipagpu` built & signed on ARM64 CI |
| 3c: **PEP** | ✅ Native clock/GDSC/TLMM/RPMh rails (`GpuDisplayKeepOn`, `UsbTypecKeepOn`, `PcieKeepOn` + `LDO5_A`/`LDO9_A`, `WcnVoteLdo16a`) + Adreno GPU ICB BCMs, internal IOCTLs (`0x88882098`), `GPU0` F-state skip |
| 4+: Peripherals | ✅ Touch/BT/Wi-Fi/Backlight/Battery paths aligned with `woa-pipa-v2` proven fixes; GPU (`pipagpu` + zap loader), Type-C & Fast-Charge (`pipausbc` + `pipabatt`) ready for hardware bring-up |

## Next steps
1. **PEP:** remove/adjust `\_SB.UARD` PEP config (or make BUSARB work: find/emulate the bus-arbiter/ICB provider), continue until boot completes with qcpep running.
2. Turn the in-memory patches into a patched, test-signed `qcpep8250.sys` + DSDT; flash; boot without the debugger.
3. AOP messages via QMP mailbox (0xC300000) instead of GLINK `rpm_requests` (needed before DSPs). CPU DVFS via EPSS (0x18591000) instead of OSM.
4. TLMM GPIO + Type-C off `genpass`; admin rights on the tablet install.
5. I2C/SPI/UART → SMMU (+IORT) → PIL + ADSP/CDSP → PMIC GLINK/UCSI/battery & charging.
6. Touch: Novatek NT36532 on QUP SE4 SPI (`0x990000`) -> `nt36532spi` + `ktz8866`.
7. Wi-Fi (QCA6390 PCIe0 `17CB:1101`, see [`WIFI_BRINGUP_GUIDE.md`](WIFI_BRINGUP_GUIDE.md)), BT (`pipabt`), GPU (Adreno 650, see [`GPU_BRINGUP_GUIDE.md`](GPU_BRINGUP_GUIDE.md)), Type-C & Battery (`pipausbc` + `pipabatt`, see [`TYPEC_BATTERY_GUIDE.md`](TYPEC_BATTERY_GUIDE.md)), audio.

## Risks
| Risk | Mitigation |
|---|---|
| Windows "Initialize disk"/format prompts for the tablet disk or `persist` | Never accept them. Scripts check exact disk/partition sizes. |
| Bad UEFI/driver | Test UEFIs with `fastboot boot`. Small driver batches with a registry snapshot. Crashed PEP boots: rebuild (`RUN_REBUILD_KNOWN_GOOD.bat`), not registry undo. |
| PEP `.ppkg` | Never install it (CRITICAL_PROCESS_DIED loop). |
| qcpep touching locked registers (LMh/OSM) | Bus hang → hard reset only (hold power ~8 s). |
| Windows 24H2+ | Stay on 22621/23H2. |
