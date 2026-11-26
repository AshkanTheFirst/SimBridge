$ErrorActionPreference = "Stop"

$adb = (Get-Command adb -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue)
if (-not $adb) {
    $sdkAdb = Join-Path $env:LOCALAPPDATA "Android\Sdk\platform-tools\adb.exe"
    if (Test-Path $sdkAdb) { $adb = $sdkAdb }
}
if (-not $adb) {
    Write-Host "[!] adb.exe not found in PATH or Android SDK." -ForegroundColor Red
    exit 1
}

Write-Host "[*] Connected devices:"
& $adb devices

Write-Host "[*] Enabling adb tcpip 5555..."
& $adb tcpip 5555
Start-Sleep -Seconds 2
& $adb wait-for-device

$pmOut = (& $adb shell pm path com.simbridge.app | Out-String).Trim()
$line = ($pmOut -split "`r?`n" | Where-Object { $_ -match "^package:" } | Select-Object -First 1)
$apkPath = if ($line) { ($line -replace "^package:", "").Trim() } else { "" }

if ([string]::IsNullOrWhiteSpace($apkPath)) {
    Write-Host "[!] com.simbridge.app is not installed on the connected Android phone." -ForegroundColor Red
    exit 1
}

Write-Host "[*] APK Path: $apkPath"
Write-Host "[*] Launching CallAudioShellDaemon (UID 2000)..."
& $adb shell "pkill -f '[C]allAudioShellDaemon' >/dev/null 2>&1 || true; CLASSPATH=$apkPath app_process / com.simbridge.app.audio.CallAudioShellDaemon </dev/null >/data/local/tmp/simbridge_audio.log 2>&1 & sleep 1"
Start-Sleep -Seconds 1
& $adb shell "cat /data/local/tmp/simbridge_audio.log; ps -A | grep app_process"

Write-Host "[OK] Phase 2 call audio helper is running on 127.0.0.1:29771. You can unplug USB now!" -ForegroundColor Green
