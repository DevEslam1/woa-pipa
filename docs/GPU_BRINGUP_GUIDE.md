# دليل تشغيل وتجربة كرت الشاشة والشاشة على Xiaomi Pad 6 (`pipa`) — المراحل 3 و4 و5

هذا الدليل يشرح خطوة بخطوة كيفية تجهيز وتثبيت واختبار حزمة الرسوميات الكاملة (**Adreno 650 / Display MDSS / Venus**) على جهاز **Xiaomi Pad 6 (`pipa` — SM8250-AC)** بأمان تام باستخدام **`fastboot boot`** دون تعديل دائم لصورة UEFI الأساسية.

---

## 0. قواعد الأمان الإلزامية قبل البدء

1. **لا تقم بعمل `fastboot flash` لصورة UEFI الاختبارية أبداً** — استخدم دائماً:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
   بهذا يظل النظام قادراً على العودة تلقائياً عند إعادة التشغيل في حال تعثّر أي تعريف.
2. **عند الدخول لوضع UEFI Mass Storage** (اضغط مطولاً على زر **خفض الصوت `Vol Down`** عند ظهور شاشة Silicium):
   - إذا ظهرت نافذة من Windows تطلب **تهيئة القرص (Initialize Disk)** أو إصلاحه، **اضغط إلغاء (Cancel) فوراً**.
3. **النسخ الاحتياطي التلقائي والاسترجاع**:
   - سكربت `phase11_gpu_stack.ps1` ينفذ نفس فحوصات القرص والقسم `35` (`241330814976` بايت) الموجودة في `phase5_drivers.ps1` ويأخذ نسخة كاملة من مجلد `Windows\System32\config` قبل أي تعديل ويحفظ مسارها في `LAST_CONFIG_SNAPSHOT.txt`.
   - في حال حدوث أي مشكلة أثناء الإقلاع، أدخل التابلت في UEFI Mass Storage وشغّل:
     ```bat
     scripts\windows\RUN_PHASE5_UNDO2.bat
     ```
4. **لا تنسخ أي ملفات ثنائية أو خاصة** (`.sys`, `.mbn`, `.bin`, `.cat`, `.pfx`, `.inf` الخاصة بـ Kona) داخل مستودع `woa-pipa/`. مكان التجهيز المحلي هو `staged_drivers/` خارج المستودع.

---

## 1. تحميل مخرجات البناء من GitHub Actions (CI Artifacts)

بعد دمج أو تشغيل سير العمل في GitHub Actions، حمّل المخرجات التالية من أحدث تشغيل ناجح:

1. **`pipa-uefi-images`** (من `.github/workflows/build-uefi.yml`):
   - يحتوي على `Mu-pipa-RELEASE.img` و`Mu-pipa-DEBUG.img` و`pipa_k-DSDT.aml`.
   - مبنية بخيار `--pipa-gpu` في `acpi/make_pipa_k.py` لتصحيح عناوين `GPU0._CRS` (`0x03D00000` / `0x03D60000` / `0x03D90000` / `0x0B290000` / `0x0B490000`) وحماية أرجل اللمس `GPIO 8..11` و`GPIO 36` من إعادة ضبط `TLMMGPIO` (توجيهها إلى `GPIO 66` `sde_te`).
2. **`pipa-drivers-arm64`** (من `.github/workflows/qcpep8250-arm64.yml`):
   - يحتوي على التعريفات المبنية والموقّعة اختبارياً:
     * `qcpep8250/` (`qcpep.sys`, `qcpep8250.inf`, `qcpep.cat`)
     * `ktz8866/` (`ktz8866.sys`, `ktz8866.inf`, `ktz8866.cat`)
     * `nt36532spi/` و`pipapwr/`
     * شهادة التوقيع الاختباري `pipa_test_cert.cer` و`pipa_test_cert.pfx` (كلمة المرور الافتراضية `pipa`).

يمكنك التحميل عبر واجهة GitHub أو عبر GitHub CLI:

```bash
# مثال للتحميل عبر gh CLI إلى مجلد artifacts/ داخل مساحة العمل
gh run download --name pipa-uefi-images --dir artifacts/pipa-uefi-images
gh run download --name pipa-drivers-arm64 --dir artifacts/pipa-drivers-arm64
```

> **ملاحظة:** على جهاز Windows الذي ستشغّل عليه السكربتات، ضع مخرجات `pipa-drivers-arm64` في `artifacts\pipa-drivers-arm64\` (أو مرّر مسارها عبر `-ArtifactsDir`).

---

## 2. تجهيز حزمة GPU والتبعيات محلياً (`prepare_pipa_gpu_driver.py`)

على نظام Linux (حيث توجد ملفات `pipa_firmware/` و`kona_bsp/`):

```bash
cd /run/media/eslam/linux/woa/woa-pipa
python3 -B scripts/prepare_pipa_gpu_driver.py \
  --woa-root /run/media/eslam/linux/woa \
  --fw-dir pipa_firmware \
  --kona-root kona_bsp \
  --out-dir staged_drivers
```

ما الذي يقوم به السكربت؟
1. يدمج فيرموير Xiaomi الموقّع باستخدام `scripts/pil_squash.py` ويتحقق من سلامة ELF (`validate_elf`):
   - `pipa_firmware/gpu/a650_zap.mdt` (+ `.b00..b02`) -> `staged_drivers/qcdx8250_pipa/qcdxkmsuc8250.mbn` مع مطابقة **SHA-256** لملف `a650_zap.elf`.
   - `pipa_firmware/video/venus.mdt` (+ `.b00..b19`) -> `staged_drivers/qcdx8250_pipa/qcvss8250.mbn`.
2. ينسخ تعريف الرسوميات `kona_bsp/Drivers/Graphics/DXKM` إلى `staged_drivers/qcdx8250_pipa/` مع حفظ نسخة احتياطية من ملفات `.mbn` الأصلية داخل `staged_drivers/kona_orig_mbn/`.
3. يولّد داخل `staged_drivers/qcdx8250_pipa/` فقط:
   - `pipa_panel_gop_handoff.reg`: إعدادات لوحة Xiaomi Pad 6 (`1800x2880` Dual-DSI 60/120/144Hz، وحماية `GpuDisplayKeepOn=1`).
   - `resign_qcdx8250_win.ps1`: سكربت Windows يعيد بناء `qcdx8250.cat` عبر `Inf2Cat.exe` ويوقّعه عبر `signtool.exe` باستخدام `pipa_test_cert.pfx` (**ضروري جداً** لأن استبدال `.mbn` يبطل التوقيع/الهاش الأصلي في `qcdx8250.cat`).
4. ينسخ مجلدات تبعيات `_DEP` الثمانية من `kona_bsp/Drivers/` إلى `staged_drivers/gpu_deps_pipa/`:
   - `SOC/TrEE`, `SOC/System/CacheController`, `SOC/HexagonLoader`, `SOC/SMMU`, `SOC/IOMMU`, `SOC/ResetPower/ResetProtectionEnabler`, `SOC/System/SCM`, `Subsystems/CombinedSubsystem`.

انقل مجلدي `staged_drivers/qcdx8250_pipa/` و`staged_drivers/gpu_deps_pipa/` (أو شاركهما) إلى جهاز Windows الذي يعمل عليه التابلت.

### إعادة توقيع `qcdx8250.cat` على Windows (قبل المرحلة 5)

إذا كان Windows SDK + WDK مثبتين على جهاز Windows، يمكن تشغيل السكربت يدوياً (أو ترك `RUN_PHASE11_STAGE4_GPU.bat` يشغّله تلقائياً):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "..\staged_drivers\qcdx8250_pipa\resign_qcdx8250_win.ps1" `
  -CertPfx "..\artifacts\pipa-drivers-arm64\pipa_test_cert.pfx"
```

---

## 3. المرحلة الثالثة (`Stage 3`): حقن واختبار تبعيات `_DEP` + `qcpep8250` + `ktz8866`

نبدأ باختبار طبقة التبعيات أولاً **بدون** تعريف GPU الكامل، للتأكد من عدم وجود أي BSOD (`0x14B` / `0x14E`) أو تعليق للنظام:

1. أدخل التابلت في وضع **UEFI Mass Storage** (`Vol Down` عند شاشة Silicium).
2. شغّل كمسؤول على Windows:
   ```bat
   scripts\windows\RUN_PHASE11_STAGE3_DEPS.bat
   ```
   هذا السكربت يستدعي `phase11_gpu_stack.ps1 -Stage Deps` ويقوم بـ:
   - أخذ نسخة احتياطية كاملة من `System32\config` وتسجيلها في `LAST_CONFIG_SNAPSHOT.txt`.
   - استيراد `pipa_test_cert.cer` إلى `AuthRoot` و`TrustedPublisher` في سجل النظام غير المتصل (`SOFTWARE`).
   - حقن تعريفات `scripts/windows/batch_gpu_deps.txt` عبر `DISM`.
   - حقن `qcpep8250` و`ktz8866` الموقّعين من CI.
   - ضبط `CrashControl` (`AutoReboot=0`) وضبط `GpuDisplayKeepOn=1` تحت `Services\qcpep\Parameters` (و`qcpep_8480\Parameters`).
   - وضع علامة إعادة التثبيت (`ConfigFlags=0x20`) على أجهزة `QCOM2576`, `QCOM258C`, `QCOM251B`, `QCOM2509`, `QCOM259B` (و`QCOM2519`, `PIPA8866`).
   - تفريغ السجل (`reg unload`) وإزالة حرف القرص المؤقت بأمان.
3. اخرج من Mass Storage (`Vol Up`) وأقلع إلى fastboot ثم اختبر بصورة UEFI الجديدة:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. تحقق من:
   - وصول Windows إلى سطح المكتب دون أخطاء.
   - استمرار عمل شاشة UEFI GOP، واللمس (`nt36532spi`)، والبلوتوث (`pipapwr`)، والإضاءة الخلفية (`ktz8866`).

---

## 4. تفعيل KDNET والاتصال عبر WinDbg (`pipa_gpu_watch.txt`)

لمراقبة تحميل التعريفات وقراءة مسجلات GPUCC/DISPCC/SMMU لحظة بلحظة قبل مرحلة الرسوميات:

1. أدخل التابلت في **UEFI Mass Storage** وشغّل:
   ```bat
   scripts\windows\RUN_PHASE9_KD_ON.bat
   ```
   (لإيقافه لاحقاً: `scripts\windows\RUN_PHASE9_KD_OFF.bat`).
2. على جهاز Windows افتح **WinDbg**:
   - **File -> Attach to kernel -> Net**
   - Port: `50000` | Key: `1.2.3.4` | فعّل **Break on connection**.
3. شغّل التابلت عبر:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. عند أول توقف (`brk`) في WinDbg نفّذ:
   ```text
   $$< C:\path\to\woa-pipa\debug\windbg\pipa_gpu_watch.txt
   ```
   سيقوم السكربت تلقائياً بـ:
   - تفعيل رسائل `IHVDRIVER`: `ed nt!Kd_IHVDRIVER_Mask 0xf`
   - وضع نقاط توقف عند تحميل: `qcpep.sys`, `qcpil8250.sys`, `qcsmmu8250.sys`, `qcdxkm8250.sys` (وبقية تعريفات `_DEP`).
   - توفير أوامر/اختصارات فحص المسجلات الفيزيائية (عند تشغيل ساعاتها):
     ```text
     !dd [uc] 0x3d90000 L20   $$ GPUCC (cx_gdsc=+0x106c, gpu_cc_cx_gmu_clk=+0x1098, cxo=+0x109c)
     !dd [uc] 0xaf00000 L20   $$ DISPCC (mdss_mdp=+0x200c, mdss_core_gdsc=+0x3000)
     !dd [uc] 0x3da0000 L20   $$ KGSL SMMU (MMU1)
     ```

---

## 5. المرحلة الخامسة (`Stage 5a`): تفعيل GPU 3D / GMU مع `GpuDisplayKeepOn=1`

بعد نجاح المرحلة 3 واتصال KDNET (يوصى ببقاء KDNET مفعلاً في أول إقلاع):

1. أدخل التابلت في **UEFI Mass Storage**.
2. شغّل كمسؤول على Windows:
   ```bat
   scripts\windows\RUN_PHASE11_STAGE4_GPU.bat
   ```
   (يعادل `phase11_gpu_stack.ps1 -Stage Gpu -DisplayKeepOn 1`):
   - يتحقق من أن `qcdx8250.cat` أعيد توقيعه (أو يشغّل `resign_qcdx8250_win.ps1` تلقائياً إذا كان WDK متوفراً).
   - يستورد `pipa_test_cert.cer` إلى `AuthRoot` و`TrustedPublisher`.
   - يطبّق `pipa_panel_gop_handoff.reg` مع بقاء `GpuDisplayKeepOn=1` (يحمي ساعات العرض `disp_cc_mdss_*` و`mdss_core_gdsc` من الإطفاء أثناء انتقالات D3/F-state الأولية).
   - يضع `ConfigFlags=0x20` على `QCOM253A` (`\_SB.GPU0`).
   - يثبت `C:\pipa-logs\dump_gpu.cmd` في `Run` لتشغيل `pnputil` و`dxdiag /t C:\pipa-logs\dxdiag.txt` تلقائياً عند تسجيل الدخول.
   - يحقن `staged_drivers\qcdx8250_pipa\qcdx8250.inf` عبر `DISM`.
3. اخرج من Mass Storage وأقلع عبر:
   ```bat
   fastboot boot Mu-pipa-RELEASE.img
   ```
4. راقب WinDbg وتحقق بعد تسجيل الدخول من:
   - عدم وجود شاشة سوداء أو أخطاء Code 43 / Code 10 في **Device Manager** (`Display adapters`).
   - مخرجات التقارير في التابلت داخل `C:\pipa-logs\`:
     * `gpu-display-devices.txt`
     * `gpu-problem-devices.txt`
     * `dxdiag.txt` (تحقق من ظهور بطاقة Adreno وتفعيل Direct3D / OpenCL / Vulkan).

---

## 6. المرحلة الخامسة ب (`Stage 5b`): اختبار `GpuDisplayKeepOn=0`، ترددات 120Hz/144Hz، وإطفاء الشاشة عبر `ktz8866`

بعد ثبات العرض في المرحلة `5a`:

1. **تعطيل قفل بقاء ساعات العرض (`GpuDisplayKeepOn=0`)**:
   - أدخل التابلت في **UEFI Mass Storage** وشغّل:
     ```bat
     scripts\windows\RUN_PHASE11_STAGE4_GPU.bat -DisplayKeepOn 0
     ```
   - أقلع عبر `fastboot boot Mu-pipa-RELEASE.img` وتأكد أن `qcpep` يدير `mdss_core_gdsc` وساعات `disp_cc_mdss_*` دون شاشة سوداء أو تجمد.
2. **اختبار ترددات الشاشة (`60 / 120 / 144 Hz`)**:
   - افتح في Windows: **Settings -> System -> Display -> Advanced display**.
   - اختبر التبديل بين `60 Hz` و`120 Hz` و`144 Hz` وتحقق من ثبات الصورة وعدم وجود وميض أو تشوّه (DSC Dual-DSI).
3. **اختبار إطفاء الشاشة والسكون والتحكم بالإضاءة عبر `ktz8866`**:
   - اضغط زر الطاقة لإطفاء الشاشة (أو انتظر مهلة إيقاف الشاشة في Windows):
     * يجب أن يتلقى تعريف `ktz8866.sys` إشعار `GUID_CONSOLE_DISPLAY_STATE` (`0` = `PowerMonitorOff`) ويُطفئ الإضاءة الخلفية بالكامل، ثم يستعيد مستوى السطوع المحفوظ عند الاستيقاظ (`1` = `PowerMonitorOn`)، ويخفّضه عند التعتيم (`2` = `PowerMonitorDim`).
   - يمكن اختبار السطوع برمجياً عبر واجهة `\\.\PipaBacklight` (أو قيمة السجل `Brightness` من `0` إلى `2047`) ومراقبة عدم تأثر شاشة اللمس `NT36532` (بقاء تغذية الانحياز `LCM_POS`/`LCM_NEG` مستقرة أثناء إطفاء الإضاءة).
4. **عند اكتمال الاختبار والنجاح الكامل**:
   - يمكنك إيقاف KDNET عبر `scripts\windows\RUN_PHASE9_KD_OFF.bat` لتحسين سرعة الإقلاع اليومي.
