# دليل تشغيل واختبار الشحن والبطارية ومنفذ USB Type-C على Xiaomi Pad 6 (`pipa`) — المرحلة 12

يشرح هذا الدليل خطوة بخطوة كيفية تفعيل واختبار **نظام البطارية (`PM8150B`)**، و**مضخة الشحن السريع (`bq2597x` / `sc8551`)**، و**منفذ USB-C (OTG / USB3 / PD / DisplayPort Alt-Mode)** على جهاز **Xiaomi Pad 6 (`pipa` — SM8250-AC)** باستخدام تعريفات Qualcomm Kona BSP والتعريفات المخصصة (`qcpep8250`, `pipausbc`, `pipabatt`) بأمان تام.

---

## 0. خريطة العتاد وبنية التعريفات على `pipa`

| المكوّن | الناقل / العنوان الفيزيائي | معرف ACPI (`_HID`) | التعريف المسؤول | الوظيفة |
|---|---|---|---|---|
| **وحدة الطاقة والبطارية** | SPMI / PM8150B | `ACPI\QCOM2531` (`PMBT`), `ACPI\QCOM252D` (`PMBM`), `ACPI\QCOM257F` (`BCL1`), `ACPI\QCOM2512` (`ADC1..3`) | `qcbattmngr8250`, `qcbattminiclass8250`, `qcfgbcl8250` + `qcfgbclext8250`, `qcadc8250` | قراءة نسبة الشحن والجهد والتيار عبر `Win32_Battery` وأيقونة بطارية Windows (`8840 mAh`, `34300 mWh`, `3.40–4.37 V`) |
| **مضخة الشحن السريع 2:1** | `i2c16` (`QUP2 SE2 @ 0x00888000`) العنوان `0x66`، مقاطعة `GPIO 68` | `ACPI\PIPA2597` (`TI BQ25970` / `Southchip SC8551`) | `pipabatt.sys` (`drivers/pipabatt/`) | مراقبة قياسات الشحن (`VBUS/IBUS/VBAT/IBAT/VOUT/TDIE`) وحماية OVP/OCP؛ **إيقاف الضخ افتراضياً (`EnableFastChargePump=0`)** |
| **متحكم Type-C في PMIC** | SPMI / PM8150B (`LDO2_A 3.1V`) | `ACPI\QCOM2582` (`PTCC`) | `qcpmictcc8250` | اكتشاف كابل USB-C وتوجيه CC1/CC2 وتبديل الدور الأولي |
| **مدير منفذ Type-C (UCM-TCPM)** | مرتبط بـ `PTCC` و`CFSA` | `ACPI\QCOM257D` (`UCP0`, `_CID QCOMFFE4`) | `qcusbctcpm8250` | التفاوض عبر USB PD (`Sink 5V/3A, 5-9V/5A`, `Source 5V/3A`) وDisplayPort Alt-Mode (`SVID 0xFF01`, `VDO 0x1C46`) |
| **مبدّل SBU / الصوت التناظري** | `i2c15` (`QUP2 SE1 @ 0x00884000`) العنوان `0x42` | `ACPI\FSA04480` (`CFSA`) | `pipausbc.sys` (`drivers/pipausbc/`) | توجيه خطوط SBU (`AUX`/`HPD`/Audio) ومراقبة حالة التحويل |
| **مقوّي الإشارة USB3 / DP-Alt** | `i2c17` (`QUP2 SE3 @ 0x0088C000`) العنوان `0x28` | `ACPI\PIPA5169` (`Parade PS5169`) | `pipausbc.sys` (`drivers/pipausbc/`) | تهيئة مسارات SuperSpeed USB3 وDisplayPort Alt-Mode (عادي / مقلوب / 2-lane / 4-lane) |
| **متحكم USB 3.0 ثنائي الدور** | `0x0A600000` (DWC3) | `ACPI\QCOM2597` / `QCOM2598` (`URS0`, `_CID QCOMFFE1`) | `urssynopsys.inf` + `qcursext.inf` + `QcXhciFilter8250` + `qcusbfn8250` + `QcUsbFnSsFilter8250` | تبديل USB Host (OTG) وUSB Device (MTP/ADB/Serial) |
| **إدارة الساعات والقنوات** | `PEP0` | `ACPI\QCOM2519` | `qcpep8250` (`qcpep.sys`) | تفعيل ساعات `QUP2 SE1..3` و`usb30_prim_gdsc` والتصويت لجهد `PPP_RESOURCE_ID_LDO2_A` (`3.1 V`) عبر `UsbTypecKeepOn=1` |

---

## 1. قواعد الأمان الإلزامية قبل البدء

1. **اختبر صورة UEFI دائماً عبر `fastboot boot`** (لا تقم بالوميض الدائم `fastboot flash` قبل التحقق الكامل):
   ```bat
   fastboot boot Mu-pipa-qpep8250.img
   ```
   تأكد أن صورة UEFI مبنية بخيارات:
   `--pipa-qup --pipa-i2c15 --pipa-battery --pipa-typec` (والتي تتضمنها `.github/workflows/build-uefi.yml`).
   > **تنبيه مهم:** تعريف `Drivers\SOC\I2C\qci2c8250.inf` يتطلب وجود هذه التعديلات في DSDT حتى لا يحاول فحص نواقل MTP غير المستخدمة ويسبب تجمد المعالج (`0x101`).
2. **أمان مضخة الشحن السريع (`bq2597x` / `sc8551`)**:
   - تعريف `pipabatt.sys` يبدأ **افتراضياً بوضع القراءة والمراقبة فقط (`EnableFastChargePump = 0`)**.
   - تبقى حدود الحماية مضبوطة تماماً حسب ملف الجهاز (`sm8250-xiaomi-pipa-pipamainline.dts`):
     * `BAT OVP = 4550 mV` (`Alarm = 4525 mV`)
     * `BUS OVP = 12000 mV` (`Alarm = 11000 mV`)
     * `BUS OCP = 3800 mA` (`Alarm = 3500 mA`)
     * `Die Thermal = 145 °C` و`AC OVP = 14 V`
   - **لا تفعّل `EnableFastChargePump = 1`** إلا بعد التأكد من استقرار قراءات `PM8150B` (`Win32_Battery`) و`pipabatt` (`BattVbusMv`, `BattVbatMv`, `BattDieTempCx10`, `ChgFaultFlags = 0`) تحت الشحن العادي عبر `PM8150B`.
3. **تحذير بخصوص `qcusbcucsi8250.inf` (`UCSI`)**:
   - **لا تقم بتثبيت** `Drivers\USB\UCSI\qcusbcucsi8250.inf` عشوائياً! هذا التعريف يطابق `ACPI\QCOM25A9` (`HID_UCS0`) غير النشط في DSDT جهاز `pipa`. يستخدم `pipa` منظومة `PTCC` (`QCOM2582`) + `qcusbctcpm8250.inf` (`QCOM257D`).
4. **احفظ نسخة السجل واسترجع عند الحاجة**:
   - سكربت `phase12_typec_battery.ps1` (ما لم تمرر `-SkipSnapshot`) يأخذ نسخة كاملة من `Windows\System32\config` قبل التعديل ويحفظ مسارها في `LAST_CONFIG_SNAPSHOT.txt`. للاسترجاع: `scripts\windows\RUN_PHASE5_UNDO2.bat`.

---

## 2. تجهيز الحزم المطلوبة من CI وKona BSP

1. حمّل أحدث مخرجات بناء التعريفات (`pipa-drivers-arm64`) من سير العمل `.github/workflows/qcpep8250-arm64.yml` (يجب أن يحتوي على الحزم السبع الموقّعة اختبارياً، ومنها `qcpep8250/`, `pipausbc/`, `pipabatt/`, وشهادة `pipa_test_cert.cer`).
2. حمّل أحدث صورة UEFI (`pipa-uefi-images`) من `.github/workflows/build-uefi.yml` المبنية مع `--pipa-battery --pipa-typec`.
3. تأكد من وجود مجلد `kona_bsp\` بجانب `woa-pipa\` (أو مرّر مساره عبر `-KonaBspDir` / `--kona-drivers`).

---

## 3. النشر من Windows (`phase12_typec_battery.ps1`)

أدخل التابلت في وضع **UEFI Mass Storage** (اضغط مطولاً على **Vol Down** عند شاشة Silicium أو أقلع `Mu-pipa-automsc.img`، وارفض أي طلب لتهيئة القرص).

### 3.1 التثبيت الكامل الموصى به (`StageAll`)
شغّل كمسؤول من مجلد `scripts\windows\`:
```bat
RUN_PHASE12_TYPEC_BATTERY.bat
```
أو مع تحديد المسارات صراحةً:
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\windows\phase12_typec_battery.ps1 `
  -Mode StageAll `
  -UsbTypecKeepOn 1 `
  -EnableFastChargePump 0 `
  -KonaBspDir C:\woa\kona_bsp `
  -DriverDir C:\woa\artifacts\pipa-drivers-arm64
```
ما الذي ينفذه `-Mode StageAll`؟
1. يكتشف قرص UFS 4K للتابلت ديناميكياً عبر `pipa_disk_lib.ps1` (يدعم **128 / 256 / 512 GB** دون أرقام أقسام ثابتة).
2. يأخذ نسخة احتياطية كاملة من `Windows\System32\config`.
3. يحقن الـ 13 تعريفاً من `scripts\windows\batch_typec_battery.txt` (`qci2c8250`, `qcadc8250`, `qcbattmngr8250`, `qcbattminiclass8250`, `qcfgbcl8250`, `qcfgbclext8250`, `qcpmictcc8250`, `qcusbctcpm8250`, `qcursext`, `QcXhciFilter8250`, `qcusbfn8250`, `QcUsbFnSsFilter8250`, `QcUSBAudio8250`).
4. يستورد `pipa_test_cert.cer` إلى مخازن السجل غير المتصل `ROOT` و`AuthRoot` و`TrustedPublisher` ويحقن `qcpep8250.inf` و`pipausbc.inf` و`pipabatt.inf`.
5. يضبط `UsbTypecKeepOn=1` (تحت `qcpep` و`qcpep_8480`)، و`EnableFastChargePump=0` (تحت `pipabatt` ومفتاح الجهاز `ACPI\PIPA2597` إن وُجد)، و`OsDefaultRoleSwitchMode=1`، و`CrashControl`.
6. **ينظّف ارتباط `genpass.inf` / NULL driver** عن `ACPI\QCOM257D` (`UCP0`) و`ACPI\QCOM250D` (`TLMM`) ويضع `ConfigFlags=0x20` لإعادة ربطهما بـ `qcusbctcpm8250.inf` و`qcgpio8250.inf`.
7. يثبّت أداة الفحص `C:\woa_pipa_check\dump_typec_battery.cmd` ويضيفها للتشغيل التلقائي عند تسجيل الدخول.

### 3.2 الأوضاع الأخرى المتوفرة (`-Mode`)
- **`DepsOnly`**: يحقن تعريفات `batch_typec_battery.txt` فقط + تنظيف `genpass`.
- **`CustomOnly`**: يستورد الشهادة ويحقن `qcpep8250` + `pipausbc` + `pipabatt` فقط.
- **`CleanupGenpass`**: يفحص `Enum\ACPI\QCOM257D` و`Enum\ACPI\QCOM250D` دون حقن تعريفات جديدة ويزيل ارتباط `genpass.inf` / NULL مع وضع `ConfigFlags=0x20`.
- **`Dump`**: يحدّث `C:\woa_pipa_check\dump_typec_battery.cmd`، ويقرأ قيم Telemetry من سجل `pipausbc` و`pipabatt`، وينسخ تقارير `C:\woa_pipa_check\*` إلى مجلد السجلات على PC.

خيارات إضافية: `-SkipSnapshot` لتخطي أخذ نسخة `System32\config`، `-AutoReboot` لتفعيل إعادة التشغيل التلقائي في `CrashControl` (الافتراضي `0` لإبقاء شاشة الخطأ ظاهرة).

---

## 4. التجهيز من Linux (`stage_drivers_offline.py --typec-battery`)

إذا كنت تجهّز قسم Windows مثبّتاً على Linux (مثلاً `/mnt/pipa_win`):

```bash
# معاينة بدون كتابة (--dry-run افتراضي)
python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --kona-drivers /path/to/kona_bsp/Drivers \
  --typec-battery

# تنفيذ فعلي + دمج السجل غير المتصل (إن توفّر hivexregedit)
sudo python3 -B scripts/linux/stage_drivers_offline.py \
  --win-root /mnt/pipa_win \
  --artifacts-dir /path/to/artifacts/pipa-drivers-arm64 \
  --kona-drivers /path/to/kona_bsp/Drivers \
  --typec-battery \
  --apply-offline-reg \
  --apply
```
> استخدم `--all` لتجهيز كامل المنظومة (Base + Type-C/Battery + GPU `staged_drivers` إذا مررت `--staged-dir`)، و`--cleanup-genpass` لفرض دمج `pipa_typec_genpass_cleanup.reg` عبر `hivexregedit`.

---

## 5. تشخيص الأعطال الشائعة (`QCOM257D` Code 10 و`genpass.inf`)

### 5.1 مشكلة ربط `genpass.inf` على `ACPI\QCOM257D` (`UCP0`) و`ACPI\QCOM250D` (`TLMM`)
- **السبب:** عند الإقلاع الأول قبل وجود تعريفات Qualcomm في مخزن النظام، يطابق Windows معرف التوافق العام `_CID = QCOMFFE4` (على `UCP0`) أو `QCOMFFE3` (على `TLMM`) مع تعريف Microsoft العام `genpass.inf` (أو يثبت NULL driver مع `ConfigFlags=0`). بعد حقن `qcusbctcpm8250.inf` / `qcgpio8250.inf` لاحقاً، يبقى الجهاز متوقفاً على `genpass.inf` أو `Disconnected` ولا يُعاد ربطه تلقائياً.
- **الحل:** نفّذ وضع التنظيف:
  ```bat
  scripts\windows\RUN_PHASE12_TYPEC_BATTERY.bat -Mode CleanupGenpass
  ```
  أو افحص على التابلت عبر `C:\woa_pipa_check\reg_typec_enum.txt` وتأكد أن `Service` أصبح `qcusbctcpm` (لـ `QCOM257D`) و`qcgpio` (لـ `QCOM250D`).

### 5.2 خطأ `Code 10 / 0xC000009E` على `ACPI\QCOM257D` (`UCP0`)
- **الأعراض:** `qcusbctcpm8250.sys` مثبّت لكنه يفشل بالبدء برمز `10 (CM_PROB_FAILED_START)` وحالة `0xC000009E` (`STATUS_INSUFFICIENT_RESOURCES`).
- **نقاط التحقق:**
  1. تأكد أن `qcpep8250` محمّل ومفعّل عليه `UsbTypecKeepOn = 1` (للتصويت لجهد `PPP_RESOURCE_ID_LDO2_A = 3.1V` وحماية `usb30_prim_gdsc` وساعات `QUP2`).
  2. تأكد أن `ACPI\QCOM2582` (`PTCC` / `qcpmictcc8250`) و`ACPI\FSA04480` (`CFSA` على `i2c15:0x42` / `pipausbc`) قد بدأا بنجاح دون أخطاء.
  3. راقب التحميل عبر WinDbg باستخدام `debug\windbg\pipa_typec_battery_watch.txt`:
     ```text
     $$< C:\path\to\woa-pipa\debug\windbg\pipa_typec_battery_watch.txt
     ```
     وفحص حالة `devnode` والساعات:
     ```text
     !devnode 0 1 ACPI\QCOM257D
     !dd [uc] 0x0010F000 L20
     !dd [uc] 0x00152010 L4
     ```
  4. **ملاحظة KDNET-over-USB:** عند تفعيل `RUN_PHASE9_KD_ON.bat`، سيظهر `URS0` بحالة `CM_PROB_USED_BY_DEBUGGER` وهذا طبيعي لأن مصحح النواة يحجز متحكم USB. لاختبار تبديل الدور OTG Host / USB Device أو شاشات DP Alt-Mode، أوقف KDNET عبر `RUN_PHASE9_KD_OFF.bat` وأعد الإقلاع.

---

## 6. قائمة التحقق بعد الإقلاع (على التابلت)

شغّل `C:\woa_pipa_check\dump_typec_battery.cmd` كمسؤول (أو التقط مخرجات التشغيل التلقائي):
1. **البطارية (`win32_battery.txt` و`pnp_battery.txt`)**:
   - ظهور نسبة البطارية وحالة الشحن/التفريغ في شريط مهام Windows وفي `Win32_Battery`.
   - `QCOM2531` (`qcbattmngr`), `QCOM252D` (`qcbattminiclass`), `QCOM257F` (`qcfgbcl`), `QCOM2512` (`qcADC`) بحالة `Started`.
2. **مضخة الشحن (`reg_pipabatt.txt`)**:
   - تعرّف `pipabatt` على شريحة `BQ25970` (`0x08`) أو `SC8551` (`0x02`/`0x01`) على `i2c16:0x66`، وظهور قياسات `BattVbusMv` و`BattVbatMv` و`BattDieTempCx10` مع `ChgPumpEnabled = 0` و`ChgFaultFlags = 0`.
3. **منفذ Type-C وOTG وDP Alt-Mode (`reg_pipausbc.txt` و`pnp_usbdevice.txt`)**:
   - تعرّف `pipausbc` على `FSA04480` (`i2c15:0x42`) و`PIPA5169` (`i2c17:0x28`) دون أخطاء.
   - `QCOM2582` (`qcpmictcc`) و`QCOM257D` (`qcusbctcpm`) و`QCOM2597` (`URS0` + `qcursext`) بحالة `Started`.
   - اختبار: وصل فلاشة USB-C (OTG Host)، وصل الكابل بحاسوب (USB Device)، واختبر شاشة خارجية USB-C -> HDMI/DP (DisplayPort Alt-Mode عبر `PS5169` + `FSA4480` + `UCP0`).
