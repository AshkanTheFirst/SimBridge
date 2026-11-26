# راهنمای ساخت و نصب SimBridge با xtool (جایگزین SideStore / Xcode)

این پروژه به ساختار **SwiftPM + `xtool.yml`** (`Package.swift` + `xtool.yml` + `SimBridgeShared` + `SimBridgeWidget`) مهاجرت داده شده تا هم با **`xtool`** روی WSL/Linux/macOS و هم در **GitHub Actions** بیلد شود.

---

## روش ۱: نصب مستقیم روی آیفون با `xtool` (از ویندوز با WSL)

### پیش‌نیازها
1. نصب WSL در پاورشل ویندوز (Administrator):
   ```powershell
   wsl --install
   ```
2. نصب Swift 6+ و پیش‌نیازها داخل WSL (Ubuntu):
   ```bash
   sudo apt-get update && sudo apt-get install -y usbmuxd libimobiledevice-utils
   ```
3. دانلود آخرین نسخه `xtool` از [xtool-org/xtool Releases](https://github.com/xtool-org/xtool/releases):
   ```bash
   curl -fL "https://github.com/xtool-org/xtool/releases/latest/download/xtool-$(uname -m).AppImage" -o xtool
   chmod +x xtool
   sudo mv xtool /usr/local/bin/xtool
   ```
4. دانلود `Xcode.xip` از سایت اپل و اجرای راه‌اندازی اولیه:
   ```bash
   xtool setup
   ```
   * در بخش احراز هویت، گزینه **Password** را انتخاب کرده و Apple ID رایگان خودتان را وارد کنید.
5. اتصال USB آیفون به WSL (با `usbipd-win` روی ویندوز) و اجرا داخل پوشه `ios/`:
   ```bash
   cd ios
   xtool dev
   ```
   `xtool` پروژه، آیکون و اکستنشن **Live Activity / Dynamic Island (`SimBridgeWidget`)** را کامپایل، امضا و روی آیفون نصب می‌کند.

---

## روش ۲: بیلد ابری در GitHub Actions (بدون دانلود Xcode.xip)
با هر Push به شاخه `main`، گیت‌هاب اکشن خودکار تست‌های واحد را اجرا کرده و فایل‌های `SimBridge-Android-APK` و `SimBridge-iOS-IPA` را تولید می‌کند (که می‌توانید با Sideloadly یا `xtool` نصب کنید).

---

## فعال‌سازی صدای مکالمه (فاز ۲) روی Huawei nova 7i
برای فعال‌سازی پل صوتی تماس بدون نیاز به روت:
1. روی هواوی `USB debugging` را در Developer Options روشن کنید و گوشی را با کابل به ویندوز بزنید.
2. اسکریپت [scripts/enable-phase2-audio.bat](../scripts/enable-phase2-audio.bat) را اجرا کنید (یک‌بار پس از هر ری‌استارت هواوی).
3. از آن پس هنگام تماس، هر دو گوشی به یک Wi-Fi مشترک (یا هات‌اسپات هواوی) متصل باشند تا صدا به صورت رمزنگاری‌شده (`AES-256-GCM` + `IMA-ADPCM`) بین آیفون و هواوی منتقل شود.
