# Roadmap: Windows 11 ARM64 on Xiaomi Pad 6 (pipa)
_Last updated 2026-11-29._

| Phase | State |
|---|---|
| 0: Backups / ground truth | ✅ 113 partitions + GPTs MD5-verified (kept offline, not in this repo) |
| 1: UEFI from source | ✅ Upstream Mu-Silicium + RAM/PCIe0 (`PcieInitDxe` w/ `PARF_ECAM_BASE` + `BT_EN`/`WLAN_EN`) + Type-C/Battery patches; Segment-0 `MCFG` dynamically installed |
| 2: Windows install + first boot | ✅ Win11 Pro 22621, unattended; Windows (`phase*.ps1`) and Linux (`scripts/linux/install_woa_pipa.py`) installers |
| 3a: ACPI for drivers | ✅ `pipa_k` DSDT via `acpi/make_pipa_k.py` (`--pipa-gpu`, `--pipa-pcie` incl. `PCI0._CCA=0`, `--pcie-nopep`, `--pipa-battery`, `--pipa-typec`, `--pipa-audio`) |
| 3b: Kona BSP + Custom Drivers | ✅ 10 ARM64 CI drivers built & signed (`qcpep8250`, `ktz8866` gamma/ramp/`D0Exit`, `nt36532spi` display-state + real scan time + optional IRQ, `pipapwr` `D0Exit` IBS sleep + resume recovery, `pipabt` `EnableLegacyBtProbe=0`, `pipausbc` `FSA4480`->`PS5169` auto-sync + suspend EQ restore, `pipabatt` 30 s watchdog + thermal/voltage cutback, `pipafg` `PASSIVE_LEVEL` SPMI + thresholded notify, `pipagpu` live MMIO `GET_STATUS` + `ZapMdtSize`, `pipaamp` `SET_VOLUME` + fault recovery) |
| 3c: **PEP** | ✅ Native clock/GDSC/TLMM/RPMh rails (`GpuDisplayKeepOn`, `UsbTypecKeepOn`, `PcieKeepOn` + `LDO5_A`/`LDO9_A`, `WcnVoteLdo16a`, `AudioKeepOn` + `TertTdmPinInit`, `VerboseTrace`, opt-in `EnableQmpLoadState`) + Adreno GPU ICB BCMs, internal IOCTLs (`0x88882098`), `GPU0` F-state skip |
| 4+: Peripherals | ✅ Touch/BT/Wi-Fi/Backlight/Battery paths hardened for sleep/resume and safety; GPU (`pipagpu` + Zap loader + `analyze_qcdx8250.py`), Type-C & Fast-Charge (`pipausbc` + `pipabatt`), and Audio (`audio_pipa` ADSP + `pipaamp` quad `AW88261`) ready for hardware bring-up |

## Next steps
1. **PEP:** remove/adjust `\_SB.UARD` PEP config (or make BUSARB work: find/emulate the bus-arbiter/ICB provider), continue until boot completes with qcpep running.
2. Turn the in-memory patches into a patched, test-signed `qcpep8250.sys` + DSDT; flash; boot without the debugger.
3. AOP messages via QMP mailbox (0xC300000) instead of GLINK `rpm_requests` (needed before DSPs; opt-in `EnableQmpLoadState=1` probe available in `qcpep`). CPU DVFS via EPSS (0x18591000) instead of OSM.
4. TLMM GPIO + Type-C off `genpass`; admin rights on the tablet install.
5. I2C/SPI/UART → SMMU (+IORT) → PIL + ADSP/CDSP → PMIC GLINK/UCSI/battery & charging.
6. Touch & Backlight: Novatek NT36532 on QUP SE4 SPI (`0x990000`) -> `nt36532spi` (`GUID_CONSOLE_DISPLAY_STATE` lift/recovery, `KeQueryInterruptTime` scan delta, optional GPIO IRQ) + `ktz8866` (`500 ms` SPB timeout, `GammaCurve=1`, `RampStepMs=512`, `KtzD0Exit`).
7. **Phase 11–14 Peripheral Bring-up Guides:**
   - Wi-Fi (QCA6390 PCIe0 `17CB:1101`) & BT (`pipapwr` `PwrD0Exit`/resume recovery + `BdAddrLo`/`BdAddrHi`; `pipabt` `EnableLegacyBtProbe=0`): see [`WIFI_BRINGUP_GUIDE.md`](WIFI_BRINGUP_GUIDE.md).
   - GPU & Display (Adreno 650, `pipagpu` Stage 3/5 auto-staging + live MMIO `IOCTL_PIPAGPU_GET_STATUS` + `ZapMdtSize` + `Services\pipagpu\Status` + `scripts/analyze_qcdx8250.py`): see [`GPU_BRINGUP_GUIDE.md`](GPU_BRINGUP_GUIDE.md).
   - Type-C, PD & Battery (`pipafg` `PASSIVE_LEVEL` SPMI + `BattD0Exit`/`D0Entry`, `pipausbc` `EnableAutoMode=1` `FSA4480`->`PS5169` auto-sync + suspend/resume EQ restore, `pipabatt` 30 s hardware watchdog + `85.0 C` / `4.45 V` safety cutback): see [`TYPEC_BATTERY_GUIDE.md`](TYPEC_BATTERY_GUIDE.md).
   - **Phase 14 Audio** (Xiaomi-signed ADSP `qcadsp8250.mbn` at `0x8BB00000`, `4x AW88261` on `i2c1`/`i2c3` + `TERTIARY_TDM_RX_0` via `pipaamp` / `ACPI\PIPA8826` + `aw882xx_acf.bin` + `IOCTL_PIPAAMP_SET_VOLUME` + 5 s fault recovery, `WCD9380` on `SWR1`/`SWR2` + `VA_MACRO`, `phase14_audio.ps1`, `stage_drivers_offline.py --audio`, and quick-win BT/USB-C audio): see [`AUDIO_BRINGUP_GUIDE.md`](AUDIO_BRINGUP_GUIDE.md).

## Risks
| Risk | Mitigation |
|---|---|
| Windows "Initialize disk"/format prompts for the tablet disk or `persist` | Never accept them. Scripts check exact disk/partition sizes. |
| Bad UEFI/driver | Test UEFIs with `fastboot boot`. Small driver batches with a registry snapshot. Crashed PEP boots: rebuild (`RUN_REBUILD_KNOWN_GOOD.bat`), not registry undo. |
| PEP `.ppkg` | Never install it (CRITICAL_PROCESS_DIED loop). |
| qcpep touching locked registers (LMh/OSM) | Bus hang → hard reset only (hold power ~8 s). |
| Raw Kona `qcadsp8250.mbn` or uncapped amp volume | Always stage Xiaomi-signed `staged_drivers/audio_pipa` via `prepare_pipa_audio_driver.py` + `resign_adsp_ext_win.ps1`; `pipaamp` enforces `-12 dB` `InitialVolAtten` default (`EnableSpeakerAmp=0` disables amp output) + 5 s rate-limited fault recovery. |
| Windows 24H2+ | Stay on 22621/23H2. |
