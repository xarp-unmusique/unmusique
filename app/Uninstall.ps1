# Unmusique uninstaller: removes the app, its shortcuts and its settings.
# Equalizer APO is left installed (it's a separate free program); Unmusique's effect on it is switched off.
Add-Type -AssemblyName PresentationFramework

$r = [System.Windows.MessageBox]::Show(
    "Remove Unmusique from this PC?`n`nYour boost and EQ will be switched off. Equalizer APO stays installed; you can remove it from Windows Settings > Apps if you want.",
    'Uninstall Unmusique', 'YesNo', 'Question')
if ($r -ne 'Yes') { exit }

$installDir = Split-Path -Parent $PSCommandPath

# switch off our settings inside Equalizer APO
foreach ($key in 'HKLM:\SOFTWARE\EqualizerAPO', 'HKLM:\SOFTWARE\WOW6432Node\EqualizerAPO') {
    try {
        $p = Get-ItemProperty -Path $key -ErrorAction Stop
        $dir = if ($p.ConfigPath) { $p.ConfigPath } else { Join-Path $p.InstallPath 'config' }
        $f = Join-Path $dir 'unmusique.txt'
        if (Test-Path $f) { [IO.File]::WriteAllText($f, "# Unmusique was uninstalled`r`n", [Text.Encoding]::ASCII) }
    } catch {}
}

foreach ($lnk in (Join-Path ([Environment]::GetFolderPath('Programs')) 'Unmusique.lnk'),
                 (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Unmusique.lnk')) {
    Remove-Item -Path $lnk -Force -ErrorAction SilentlyContinue
}
$uk = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unmusique'
try { $extra = (Get-ItemProperty -Path $uk -ErrorAction Stop).AppShortcut; if ($extra) { Remove-Item -Path $extra -Force -ErrorAction SilentlyContinue } } catch {}
Remove-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unmusique' -Recurse -Force -ErrorAction SilentlyContinue
Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Unmusique' -ErrorAction SilentlyContinue
Remove-Item -Path (Join-Path $env:APPDATA 'Unmusique') -Recurse -Force -ErrorAction SilentlyContinue

# the app folder is deleted a moment after this script exits
Start-Process -FilePath "$env:WINDIR\System32\cmd.exe" -WindowStyle Hidden -ArgumentList "/c timeout /t 2 /nobreak >nul & rmdir /s /q `"$installDir`""
[System.Windows.MessageBox]::Show('Unmusique has been removed.', 'Uninstall Unmusique') | Out-Null
