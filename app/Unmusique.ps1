#  Unmusique - a floating music widget with lyrics, a volume booster and a 10-band EQ for Windows
#  It drives Equalizer APO, which processes audio inside the Windows audio engine itself.
#  Gain and EQ there are plain IIR filters with no lookahead or extra buffer, so nothing
#  in this app adds audio delay.

param([switch]$Setup)

# If anything goes wrong, show the error on screen and save it, instead of failing silently.
trap {
    $msg = ($_ | Out-String) + "`r`nAt: " + $_.InvocationInfo.PositionMessage
    $log = Join-Path $env:APPDATA 'Unmusique\error.log'
    try { New-Item -ItemType Directory -Force -Path (Split-Path $log) | Out-Null; Set-Content -Path $log -Value $msg } catch {}
    try {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show("Unmusique couldn't start. Send this to Claude:`n`n$msg`n(Also saved to $log)", 'Unmusique') | Out-Null
    } catch { Write-Host $msg }
    exit 1
}

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$AppDir    = Split-Path -Parent $PSCommandPath
$BoostFile = 'unmusique.txt'
$DataDir   = Join-Path $env:APPDATA 'Unmusique'
# one log file for anything that goes wrong (kept small); chatty debug notes only when UNMUSIQUE_DEBUG=1
$LogPath  = Join-Path $DataDir 'unmusique.log'
$DebugLog = ($env:UNMUSIQUE_DEBUG -eq '1')
function Write-Log([string]$area, [string]$text) {
    try {
        if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Force -Path $DataDir | Out-Null }
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 256KB) { Move-Item -Path $LogPath -Destination (Join-Path $DataDir 'unmusique.old.log') -Force }
        Add-Content -Path $LogPath -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  [' + $area + ']  ' + $text.Trim())
    } catch {}
}
$StatePath = Join-Path $DataDir 'state.json'
$StateBak = Join-Path $DataDir 'state.backup.json'
$PresetPath = Join-Path $DataDir 'presets.json'
$inv = [Globalization.CultureInfo]::InvariantCulture

$VOL_MIN = 100; $VOL_MAX = 400
$EQ_MAX = 12
$PRE_TOP = 12.04   # exactly 4x louder = 400%
$PRE_MIN = -100.0  # 0% = silent
# the volume slider is in % (0 to 400, straight line); underneath it's a preamp in dB
function Pre-Pct([double]$db) { if ($db -le -99) { return 0 }; return [Math]::Round([Math]::Pow(10, $db / 20.0) * 100) }
function Pre-Frac([double]$db) { return [Math]::Min(1.0, [Math]::Max(0.0, (Pre-Pct $db) / 400.0)) }
function Pre-FromPct([double]$pct) { $pct = [Math]::Min(400.0, [Math]::Max(0.0, $pct)); if ($pct -le 0) { return $PRE_MIN }; if ($pct -ge 400) { return $PRE_TOP }; return 20 * [Math]::Log10($pct / 100.0) }
function Pre-FromFrac([double]$f) { return Pre-FromPct ([Math]::Round([Math]::Min(1.0, [Math]::Max(0.0, $f)) * 80) * 5) }
function Pre-Db([double]$db) { if ($db -le -99) { return 'muted' }; return $(if ($db -ge 0) { '+' } else { '' }) + $db.ToString('0.0', $inv) + ' dB' }
$Freqs  = [double[]](32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000)
$FreqLabels = '32', '64', '125', '250', '500', '1k', '2k', '4k', '8k', '16k'
$BandQ = 1.41
$BassFc = 105; $BassGain = 6

# ------------------------------------------------------------------ run as Unmusique.exe
# Windows shows a program's own icon on the taskbar. Running inside powershell.exe means PowerShell's icon,
# so on first launch Unmusique builds a tiny Unmusique.exe (with its logo) using the C# compiler that ships
# with Windows, points its shortcuts at it, and from then on runs inside that.
$ExePath = Join-Path $AppDir 'Unmusique.exe'
$InExe = ([Diagnostics.Process]::GetCurrentProcess().ProcessName -eq 'Unmusique')
$UninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unmusique'
$RunKeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

function Build-Launcher {
    $src = @'
using System;
using System.IO;
using System.Threading;
using System.Runtime.InteropServices;
using System.Management.Automation;
using System.Management.Automation.Runspaces;

static class UnmusiqueHost {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBoxW(IntPtr h, string text, string caption, uint type);

    static void Run(string script) {
        InitialSessionState iss = InitialSessionState.CreateDefault();
        iss.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
        using (Runspace rs = RunspaceFactory.CreateRunspace(iss)) {
            rs.ApartmentState = ApartmentState.STA;
            rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
            rs.Open();
            using (PowerShell ps = PowerShell.Create()) {
                ps.Runspace = rs;
                ps.AddCommand(script);
                ps.Invoke();
            }
        }
    }

    // If Unmusique can't even start (say a broken update), it fixes itself: it fetches the newest files from
    // GitHub, checks each one, puts them in place, and tries again. So a bad update can't lock you out.
    static bool Repair(string dir) { return Repair(dir, false); }
    static bool Repair(string dir, bool onlyIfNewer) {
        try {
            System.Net.ServicePointManager.SecurityProtocol |= (System.Net.SecurityProtocolType)3072;   // TLS 1.2
            var wc = new System.Net.WebClient(); wc.Headers["User-Agent"] = "Unmusique-repair";
            string baseUrl = "https://raw.githubusercontent.com/xarp-unmusique/unmusique/main";
            try {
                wc.Headers["Accept"] = "application/vnd.github.sha";
                string sha = wc.DownloadString("https://api.github.com/repos/xarp-unmusique/unmusique/commits/main").Trim();
                if (System.Text.RegularExpressions.Regex.IsMatch(sha, "^[0-9a-f]{40}$")) baseUrl = "https://raw.githubusercontent.com/xarp-unmusique/unmusique/" + sha;
            } catch { }
            wc.Headers.Remove("Accept");
            string man = wc.DownloadString(baseUrl + "/version.json?t=" + DateTime.UtcNow.Ticks);
            int fi = man.IndexOf("\"files\""); if (fi < 0) return false;
            var got = 0;
            foreach (System.Text.RegularExpressions.Match m in System.Text.RegularExpressions.Regex.Matches(man.Substring(fi), "\"([^\"/\\\\:]+)\"\\s*:\\s*\"([0-9a-f]{64})\"")) {
                string name = m.Groups[1].Value, want = m.Groups[2].Value;
                if (name.Contains("..")) continue;
                byte[] data = wc.DownloadData(baseUrl + "/app/" + Uri.EscapeDataString(name) + "?t=" + DateTime.UtcNow.Ticks);
                string have;
                using (var sh = System.Security.Cryptography.SHA256.Create()) have = BitConverter.ToString(sh.ComputeHash(data)).Replace("-", "").ToLowerInvariant();
                if (have != want) return false;
                string local = Path.Combine(dir, name), mine = "";
                try { using (var sh2 = System.Security.Cryptography.SHA256.Create()) mine = BitConverter.ToString(sh2.ComputeHash(File.ReadAllBytes(local))).Replace("-", "").ToLowerInvariant(); } catch { }
                if (mine == want) { if (!onlyIfNewer) got++; continue; }
                File.WriteAllBytes(local, data); got++;
            }
            return got > 0;
        } catch { return false; }
    }

    [STAThread]
    static int Main() {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "Unmusique.ps1");
        try {
            try { Run(script); }
            catch (ParseException) {
                // the script itself is broken: repair from GitHub and start again
                if (!Repair(dir)) throw;
                Run(script);
            }
            catch (Exception) {
                // it broke while starting: if GitHub has something newer, put it in and start again
                if (!Repair(dir, true)) throw;
                Run(script);
            }
            return 0;
        } catch (Exception ex) {
            try {
                string log = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Unmusique");
                Directory.CreateDirectory(log);
                File.WriteAllText(Path.Combine(log, "error.log"), ex.ToString());
            } catch { }
            MessageBoxW(IntPtr.Zero, "Unmusique couldn't start. Send this to Claude:\n\n" + ex.Message, "Unmusique", 0x10);
            return 1;
        }
    }
}
'@
    $cp = New-Object System.CodeDom.Compiler.CompilerParameters
    $cp.GenerateExecutable = $true
    $cp.GenerateInMemory = $false
    $cp.OutputAssembly = $ExePath
    $ico = Join-Path $AppDir 'Unmusique.ico'
    $cp.CompilerOptions = '/target:winexe /optimize+ /win32icon:"' + $ico + '"'
    [void]$cp.ReferencedAssemblies.Add('System.dll')
    [void]$cp.ReferencedAssemblies.Add('System.Core.dll')
    [void]$cp.ReferencedAssemblies.Add([System.Management.Automation.PSObject].Assembly.Location)
    Add-Type -TypeDefinition $src -Language CSharp -CompilerParameters $cp
}

function Update-Shortcuts {
    $sh = New-Object -ComObject WScript.Shell
    $links = @((Join-Path ([Environment]::GetFolderPath('Programs')) 'Unmusique.lnk'), (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Unmusique.lnk'))
    try { $extra = (Get-ItemProperty -Path $UninstallKey -ErrorAction Stop).AppShortcut; if ($extra) { $links += [string]$extra } } catch {}
    foreach ($lnkPath in $links) {
        if (-not (Test-Path $lnkPath)) { continue }
        $l = $sh.CreateShortcut($lnkPath)
        if ($l.TargetPath -ne $ExePath) {
            $l.TargetPath = $ExePath; $l.Arguments = ''; $l.WorkingDirectory = $AppDir; $l.IconLocation = $ExePath + ',0'
            $l.Save()
        }
    }
    try { if ((Get-ItemProperty -Path $RunKeyPath -Name 'Unmusique' -ErrorAction Stop).Unmusique) { Set-ItemProperty -Path $RunKeyPath -Name 'Unmusique' -Value ('"' + $ExePath + '"') } } catch {}
    try { Set-ItemProperty -Path $UninstallKey -Name 'DisplayIcon' -Value ($ExePath + ',0') -ErrorAction Stop } catch {}
}

$LauncherVer = '3'
$LauncherMark = Join-Path $AppDir 'launcher.ver'
function Test-LauncherOld { try { return ((Get-Content -Path $LauncherMark -Raw -ErrorAction Stop).Trim() -ne $LauncherVer) } catch { return $true } }
try { Remove-Item -LiteralPath (Join-Path $AppDir 'Unmusique.old.exe') -Force -ErrorAction SilentlyContinue } catch {}
if (-not $Setup -and $InExe -and (Test-LauncherOld)) {
    try {
        Move-Item -LiteralPath $ExePath -Destination (Join-Path $AppDir 'Unmusique.old.exe') -Force
        Build-Launcher
        if (Test-Path $ExePath) { Set-Content -Path $LauncherMark -Value $LauncherVer } else { Move-Item -LiteralPath (Join-Path $AppDir 'Unmusique.old.exe') -Destination $ExePath -Force }
    } catch { Write-Log 'launcher' ('upgrade: ' + ($_ | Out-String)); if (-not (Test-Path $ExePath)) { try { Move-Item -LiteralPath (Join-Path $AppDir 'Unmusique.old.exe') -Destination $ExePath -Force } catch {} } }
}
if (-not $Setup -and -not $InExe) {
    try {
        if (-not (Test-Path $ExePath) -or (Test-LauncherOld)) { try { Remove-Item -LiteralPath $ExePath -Force -ErrorAction Stop } catch {}; Build-Launcher; if (Test-Path $ExePath) { Set-Content -Path $LauncherMark -Value $LauncherVer } }
        if (Test-Path $ExePath) {
            Update-Shortcuts
            Start-Process -FilePath $ExePath -WorkingDirectory $AppDir
            exit
        }
    } catch {
        Write-Log 'launcher' ($_ | Out-String)
        # if the launcher can't be built, carry on inside PowerShell as before
    }
}

# ------------------------------------------------------------------ only one Unmusique at a time
# A second copy hands over to the one that's already open (brings it to the front) and quits.
$OneMutex = New-Object Threading.Mutex($false, 'Local\Unmusique.SingleInstance')
$OneShow  = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, 'Local\Unmusique.ShowWidget')
$OneHeld = $false
try { $OneHeld = $OneMutex.WaitOne(4000) }                       # brief wait covers the restart after an update
catch [Threading.AbandonedMutexException] { $OneHeld = $true }   # the last copy crashed: take over
if (-not $OneHeld) { try { [void]$OneShow.Set() } catch {}; exit }
function Release-SingleInstance { if ($OneHeld) { try { $OneMutex.ReleaseMutex() } catch {}; $script:OneHeld = $false } }

# ------------------------------------------------------------------ Equalizer APO plumbing
function Get-ApoConfigDir {
    foreach ($key in 'HKLM:\SOFTWARE\EqualizerAPO', 'HKLM:\SOFTWARE\WOW6432Node\EqualizerAPO') {
        try {
            $props = Get-ItemProperty -Path $key -ErrorAction Stop
            if ($props.ConfigPath -and (Test-Path $props.ConfigPath)) { return $props.ConfigPath }
            if ($props.InstallPath) {
                $c = Join-Path $props.InstallPath 'config'
                if (Test-Path $c) { return $c }
            }
        } catch {}
    }
    $fallback = Join-Path $env:ProgramFiles 'EqualizerAPO\config'
    if (Test-Path $fallback) { return $fallback }
    return $null
}

function Read-Text($path) {
    if (Test-Path $path) {
        $t = [IO.File]::ReadAllText($path)
        if ($t) { return $t }
    }
    return ''
}

function Test-Writable($path) {
    try { [IO.File]::Open($path, 'Open', 'ReadWrite', 'ReadWrite').Close(); return $true } catch { return $false }
}

function Test-Included($dir) {
    return (Read-Text (Join-Path $dir 'config.txt')) -match '(?im)^\s*Include:\s*unmusique\.txt\s*$'
}

function Invoke-Setup($dir) {
    $boost = Join-Path $dir $BoostFile
    if (-not (Test-Path $boost)) {
        [IO.File]::WriteAllText($boost, "# Unmusique`r`n", [Text.Encoding]::ASCII)
    }
    $cfg = Join-Path $dir 'config.txt'
    $txt = Read-Text $cfg
    $clean = [regex]::Replace($txt, '(?im)^\s*Include:\s*(xarp-boost|thornveil)\.txt\s*\r?\n?', '')
    if ($clean -ne $txt) { [IO.File]::WriteAllText($cfg, $clean, [Text.Encoding]::ASCII) }
    if (-not (Test-Included $dir)) {
        [IO.File]::AppendAllText($cfg, "`r`nInclude: $BoostFile`r`n", [Text.Encoding]::ASCII)
    }
    # Equalizer APO ships with a sample setup (everything 6 dB quieter plus a small bass boost). Take it out so
    # sound stays exactly as loud as before Unmusique
    $txt = Read-Text $cfg
    $nt = [regex]::Replace($txt, '\A\s*Preamp:\s*-6 dB\s*\r?\n\s*Include:\s*example\.txt\s*\r?\n', '')
    if ($nt -ne $txt) { [IO.File]::WriteAllText($cfg, $nt, [Text.Encoding]::ASCII) }
    & icacls.exe $boost /grant '*S-1-5-32-545:(M)' | Out-Null   # BUILTIN\Users: modify
}

$apoDir = Get-ApoConfigDir
if ($Setup) { if ($apoDir) { Invoke-Setup $apoDir }; exit }

if (-not $apoDir) {
    $r = [System.Windows.MessageBox]::Show(
        "Unmusique needs Equalizer APO (free) so it can boost with zero delay.`n`n" +
        "1. Install Equalizer APO and tick your speakers/headphones in its Device Selector.`n" +
        "2. Restart your PC.`n3. Open Unmusique again.`n`nOpen the Equalizer APO download page now?",
        'Unmusique', 'YesNo', 'Information')
    if ($r -eq 'Yes') { Start-Process 'https://sourceforge.net/projects/equalizerapo/' }
    exit
}

$boostPath = Join-Path $apoDir $BoostFile
if (-not (Test-Path $boostPath) -or -not (Test-Writable $boostPath) -or -not (Test-Included $apoDir)) {
    try {
        Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Setup')
    } catch {
        [System.Windows.MessageBox]::Show('Unmusique needs admin once, to link itself to Equalizer APO.', 'Unmusique') | Out-Null
        exit
    }
    if (-not (Test-Writable $boostPath)) {
        [System.Windows.MessageBox]::Show("Setup didn't finish, so Unmusique can't change your audio yet.", 'Unmusique') | Out-Null
        exit
    }
}


# ------------------------------------------------------------------ own taskbar identity + icon
# Unmusique runs inside PowerShell, so by default Windows shows PowerShell's icon. This gives the window
# its own icon at the Windows level and registers it on the taskbar as its own app (name, icon, relaunch).
try {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, Pack = 4)]
public struct UmPropertyKey { public Guid fmtid; public uint pid; }

[StructLayout(LayoutKind.Explicit)]
public struct UmPropVariant {
    [FieldOffset(0)] public ushort vt;
    [FieldOffset(8)] public IntPtr p;
    [FieldOffset(16)] public IntPtr pad;
}

[ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmPropertyStore {
    void GetCount(out uint count);
    void GetAt(uint index, out UmPropertyKey key);
    void GetValue(ref UmPropertyKey key, out UmPropVariant value);
    void SetValue(ref UmPropertyKey key, ref UmPropVariant value);
    void Commit();
}

public static class UmShell {
    [DllImport("shell32.dll")]
    public static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string appId);
    [DllImport("shell32.dll")]
    static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IUmPropertyStore store);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr LoadImage(IntPtr hinst, string name, uint type, int cx, int cy, uint flags);
    [DllImport("user32.dll")]
    static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern int GetSystemMetrics(int index);

    static readonly Guid AppModelKeys = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");

    static void SetString(IUmPropertyStore store, uint pid, string value) {
        UmPropertyKey key = new UmPropertyKey(); key.fmtid = AppModelKeys; key.pid = pid;
        UmPropVariant v = new UmPropVariant(); v.vt = 31; v.p = Marshal.StringToCoTaskMemUni(value);
        try { store.SetValue(ref key, ref v); } finally { Marshal.FreeCoTaskMem(v.p); }
    }

    public static void ApplyIcon(IntPtr hwnd, string icoPath) {
        IntPtr big = LoadImage(IntPtr.Zero, icoPath, 1, GetSystemMetrics(11), GetSystemMetrics(12), 0x10);
        IntPtr small = LoadImage(IntPtr.Zero, icoPath, 1, GetSystemMetrics(49), GetSystemMetrics(50), 0x10);
        if (big != IntPtr.Zero) SendMessage(hwnd, 0x80, (IntPtr)1, big);      // WM_SETICON, ICON_BIG
        if (small != IntPtr.Zero) SendMessage(hwnd, 0x80, IntPtr.Zero, small); // WM_SETICON, ICON_SMALL
    }

    public static void ApplyTaskbarIdentity(IntPtr hwnd, string appId, string name, string icon, string relaunch) {
        Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
        IUmPropertyStore store;
        if (SHGetPropertyStoreForWindow(hwnd, ref iid, out store) != 0 || store == null) return;
        SetString(store, 5, appId);      // AppUserModel.ID
        SetString(store, 2, relaunch);   // RelaunchCommand
        SetString(store, 3, icon);       // RelaunchIconResource
        SetString(store, 4, name);       // RelaunchDisplayNameResource
        store.Commit();
        Marshal.ReleaseComObject(store);
    }
}
'@
    # Only needed when running inside powershell.exe. As Unmusique.exe, Windows uses the exe's own icon;
    # setting an ID there would pick up the old cached PowerShell icon instead.
    if (-not $InExe) { [void][UmShell]::SetCurrentProcessExplicitAppUserModelID('x4rp.Unmusique') }
} catch {}

# ------------------------------------------------------------------ audio: app volume + output level (Windows Core Audio)
try {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] public class UmDeviceEnumeratorCo { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmDeviceEnumerator {
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IUmDevice device);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IUmDevice device);
}
[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmDevice {
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
}
[ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmMeter { [PreserveSig] int GetPeakValue(out float peak); }
[ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmSessionManager2 {
    [PreserveSig] int GetAudioSessionControl(IntPtr a, int b, out IntPtr c);
    [PreserveSig] int GetSimpleAudioVolume(IntPtr a, int b, out IntPtr c);
    [PreserveSig] int GetSessionEnumerator(out IUmSessionEnumerator e);
}
[ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmSessionEnumerator {
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int GetSession(int index, [MarshalAs(UnmanagedType.IUnknown)] out object session);
}
[ComImport, Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmSessionControl2 {
    [PreserveSig] int GetState(out int s);
    [PreserveSig] int GetDisplayName(out IntPtr p);
    [PreserveSig] int SetDisplayName(IntPtr a, IntPtr b);
    [PreserveSig] int GetIconPath(out IntPtr p);
    [PreserveSig] int SetIconPath(IntPtr a, IntPtr b);
    [PreserveSig] int GetGroupingParam(out Guid g);
    [PreserveSig] int SetGroupingParam(IntPtr a, IntPtr b);
    [PreserveSig] int RegisterAudioSessionNotification(IntPtr a);
    [PreserveSig] int UnregisterAudioSessionNotification(IntPtr a);
    [PreserveSig] int GetSessionIdentifier(out IntPtr p);
    [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr p);
    [PreserveSig] int GetProcessId(out uint pid);
}
[ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmSimpleVolume {
    [PreserveSig] int SetMasterVolume(float level, ref Guid ctx);
    [PreserveSig] int GetMasterVolume(out float level);
    [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx);
    [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
}
[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUmEndpointVolume {
    [PreserveSig] int RegisterControlChangeNotify(IntPtr a);
    [PreserveSig] int UnregisterControlChangeNotify(IntPtr a);
    [PreserveSig] int GetChannelCount(out uint c);
    [PreserveSig] int SetMasterVolumeLevel(float db, ref Guid ctx);
    [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid ctx);
    [PreserveSig] int GetMasterVolumeLevel(out float db);
    [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
}

public static class UmAudio {
    static IUmMeter meter;
    static DateTime meterAt = DateTime.MinValue;

    static object Activate(string iid) {
        IUmDeviceEnumerator en = (IUmDeviceEnumerator)new UmDeviceEnumeratorCo();
        IUmDevice dev;
        if (en.GetDefaultAudioEndpoint(0, 1, out dev) != 0 || dev == null) return null;   // render, multimedia
        Guid g = new Guid(iid);
        object o;
        if (dev.Activate(ref g, 23, IntPtr.Zero, out o) != 0) return null;
        return o;
    }

    // which output the level is read from: your real speakers / headphones ("" = Windows' default output).
    // With channels a cable can be Windows' default, and that only hears part of what you hear.
    public static string MeterId = "";
    static string meterOf = "";
    // overall output level (0..1) of the speakers/headphones
    public static float Peak() {
        try {
            if (meter == null || meterOf != MeterId || (DateTime.Now - meterAt).TotalSeconds > 4) {
                meter = null; meterOf = MeterId; meterAt = DateTime.Now;
                if (MeterId != "") {
                    IUmDeviceEnumerator en = (IUmDeviceEnumerator)new UmDeviceEnumeratorCo(); IUmDevice dev;
                    if (en.GetDevice(MeterId, out dev) == 0 && dev != null) { Guid g = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"); object o; if (dev.Activate(ref g, 23, IntPtr.Zero, out o) == 0) meter = o as IUmMeter; }
                }
                if (meter == null) meter = Activate("C02216F6-8C67-4B5B-9D00-D008E73E0064") as IUmMeter;
            }
            float p = 0;
            if (meter != null) meter.GetPeakValue(out p);
            return p;
        } catch { meter = null; return 0f; }
    }

    static IUmSimpleVolume FindApp(string proc) {
        if (string.IsNullOrEmpty(proc)) return null;
        IUmSessionManager2 mgr = Activate("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F") as IUmSessionManager2;
        if (mgr == null) return null;
        IUmSessionEnumerator en;
        if (mgr.GetSessionEnumerator(out en) != 0 || en == null) return null;
        int n; en.GetCount(out n);
        for (int i = 0; i < n; i++) {
            object s; en.GetSession(i, out s);
            IUmSessionControl2 c = s as IUmSessionControl2;
            if (c == null) continue;
            uint pid; c.GetProcessId(out pid);
            try {
                Process p = Process.GetProcessById((int)pid);
                if (string.Equals(p.ProcessName, proc, StringComparison.OrdinalIgnoreCase)) return s as IUmSimpleVolume;
            } catch { }
        }
        return null;
    }

    // volume of the app that's playing on the default device; -1 if it has no sound there (never the whole-PC volume)
    public static float GetVolume(string proc) {
        try {
            if (string.IsNullOrEmpty(proc)) return -1f;
            float l; IUmSimpleVolume v = FindApp(proc);
            if (v != null) { v.GetMasterVolume(out l); return l; }
            return -1f;
        } catch { return -1f; }
    }

    // sets one app's own volume. If the app has no sound session right now, it does nothing and returns false:
    // it must NEVER fall back to the whole-PC volume (that would turn down everything, not just the app).
    public static bool SetVolume(string proc, float level) {
        try {
            if (string.IsNullOrEmpty(proc)) return false;
            Guid ctx = Guid.Empty;
            IUmSimpleVolume v = FindApp(proc);
            if (v != null) { v.SetMasterVolume(level, ref ctx); return true; }
            return false;
        } catch { return false; }
    }


    static int ForAll(string proc, Action<IUmSimpleVolume> act) {
        int hits = 0;
        try {
            IUmSessionManager2 mgr = Activate("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F") as IUmSessionManager2;
            if (mgr == null) return 0;
            IUmSessionEnumerator en;
            if (mgr.GetSessionEnumerator(out en) != 0 || en == null) return 0;
            int n; en.GetCount(out n);
            for (int i = 0; i < n; i++) {
                object s; en.GetSession(i, out s);
                IUmSessionControl2 c = s as IUmSessionControl2;
                if (c == null) continue;
                uint pid; c.GetProcessId(out pid);
                try {
                    if (string.Equals(Process.GetProcessById((int)pid).ProcessName, proc, StringComparison.OrdinalIgnoreCase)) {
                        IUmSimpleVolume v = s as IUmSimpleVolume; if (v != null) { act(v); hits++; }
                    }
                } catch { }
            }
        } catch { }
        return hits;
    }
    public static int SetAppMute(string proc, bool mute) { Guid g = Guid.Empty; return ForAll(proc, v => v.SetMute(mute, ref g)); }
    public static int SetAppVolumeAll(string proc, float level) { Guid g = Guid.Empty; return ForAll(proc, v => v.SetMasterVolume(level, ref g)); }
}
'@
    $AudioOk = $true
} catch { $AudioOk = $false }

# ------------------------------------------------------------------ state + presets
$BuiltIn = [ordered]@{
    'Flat'         = @{ Gains = @(0, 0, 0, 0, 0, 0, 0, 0, 0, 0);      Bass = $false }
    'Bass boost'   = @{ Gains = @(6, 5, 4, 2, 0, 0, 0, 0, 0, 0);      Bass = $false }
    'Vocal'        = @{ Gains = @(-2, -1, 0, 1, 3, 3, 2, 1, 0, -1);   Bass = $false }
    'Treble'       = @{ Gains = @(0, 0, 0, 0, 0, 1, 2, 4, 5, 5);      Bass = $false }
    'Loudness'     = @{ Gains = @(4, 3, 1, 0, -1, 0, 1, 2, 3, 3);     Bass = $true }
}
$Accents = [ordered]@{ Crimson = '#D2354C'; Chrome = '#E6E6EE'; Ice = '#8FB8FF'; Violet = '#A98BFF'; Rose = '#FF8FC0'; Lime = '#9BE36A'; Amber = '#F2B35B' }

$SetBools = @('LogoGrad', 'LogoShadow', 'Viz', 'ArtBg', 'Intro', 'WelcomeAvatar', 'WelcomeClock', 'WelcomeRandom', 'HoverOpen', 'FoldToLogo', 'HideFullscreen', 'OnTop', 'MusicFirst', 'TimeLeft', 'PillLyric', 'OrbLyric', 'BeatSway', 'SkipAds', 'AutoUpdate')
$S = @{
    Preamp = 0.0; Gains = [double[]](0, 0, 0, 0, 0, 0, 0, 0, 0, 0); Bass = $false; Enabled = $true; Preset = 'Flat'
    Accent = '#D2354C'; Lyrics = $true; Left = $null; Top = $null
    Profiles = $null; Edit = 'Master'; Active = 'Master'; AccentMode = 'Fixed'; Scale = 1.0; Mini = $false; Font = 'default'; BeatFx = $false; ShowBpm = $false; LyricColor = 'white'
    Viz = $true; ArtBg = $true; Intro = $true; HoverOpen = $true; FoldToLogo = $false; HideFullscreen = $false; BgStyle = 'album'; BgColor = '#2A2E3A'; BgOpacity = 1.0; FoldMs = 900; OnTop = $true; MusicFirst = $true; TimeLeft = $false
    PillLyric = $true; OrbLyric = $true; BeatSway = $true; SkipAds = $true; AutoUpdate = $true; LyricSize = 1.0; LyricOpacity = 1.0; WelcomeAvatar = $true; WelcomeClock = $true; WelcomeRandom = $true; LastGreet = ''; WelcomeMsg = '{greeting}, {name}'; WelcomeSub = 'Ready when you are.'; WelcomeLayout = 'card'; WelcomeBg = 'accent'; WelcomeSecs = 2.8; Prof = @{}; LogoScale = 1.0; LogoHomeX = $null; LogoHomeY = $null; LyricShift = 0.0; LogoStyle = 'solid'; LogoColor = 'album'; LogoGrad = $false; LogoOpacity = 1.0; LogoGlow = 'soft'; LogoShadow = $true; PulseMode = 'tempo'; LogoDesign = 'unmusique'; LogoColorBy = @{}; CommAuthor = ''; AppEqSeen = $false; CardH = 468; StreamMode = $false; EngineInDiscord = $true; StreamAuto = $true; StreamByAuto = $false; Direct = @{ Game = $true; Chat = $true }; RebootFor = ''; ChannelsDeclined = $false; UserPicked = @{}; CableAsked = $false; ChatFixed = @{}; ChanOff = @{}; NameSkip = ''; RenamePending = $false; BtnStyle = 'soft'; BtnStrength = 'normal'; BtnShadow = $false; Channels = $false; RouteGame = ''; RouteChat = ''; RouteMedia = ''; RouteBrowser = ''; RouteAux = ''; RouteMic = ''; OutGame = ''; OutChat = ''; OutMedia = ''; OutBrowser = ''; OutAux = ''; MicIn = ''; OutId = ''; AuxDefault = $false; AutoSort = $true; SpareOuts = $false; MutedSpares = @{}; AppMap = @{}; OpenDir = 'auto'; EqSide = 'auto'; LogoLyricSide = 'auto'
    Expanded = $false; View = 'Player'; DragIdx = -1; HoverIdx = -1; Tween = $null; Nodes = @(); NodeScales = @()
    IntroGains = $null
}
$UserPresets = [ordered]@{}

if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }
# Your settings live in %APPDATA%\Unmusique, apart from the app, so updates never touch them. Each setting is read on
# its own: if one can't be read (say a newer version stored it differently), only that one falls back to its default.
$LoadErrs = @(); $StateLoaded = $false
try {
    $j = Read-Text $StatePath
    $o = $null
    $mainBad = $false
    if ($j) { try { $o = $j | ConvertFrom-Json } catch { $mainBad = $true; $LoadErrs += 'state.json could not be read' } }
    if (-not $o) {
        # a broken or missing state.json: use the backup from the last good save
        $jb = Read-Text $StateBak
        if ($jb) { try { $o = $jb | ConvertFrom-Json; Write-Log 'settings' 'restored settings from the backup' } catch {} }
    }
    if ($mainBad) { try { Copy-Item -LiteralPath $StatePath -Destination ($StatePath + '.unreadable-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) -Force } catch {} }
    if ($o) {
        try {
            if ($null -ne $o.Preamp) { $S.Preamp = [double]$o.Preamp }
            elseif ($o.Volume) { $S.Preamp = 20 * [Math]::Log10([Math]::Max(100.0, [double]$o.Volume) / 100.0) }   # older versions stored a %
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            $S.Preamp = [Math]::Min($PRE_TOP, [Math]::Max($PRE_MIN, $S.Preamp))
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Gains -and @($o.Gains).Count -eq 10) { $S.Gains = [double[]]@($o.Gains) }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            $S.Bass = [bool]$o.Bass
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.Enabled) { $S.Enabled = [bool]$o.Enabled }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Preset) { $S.Preset = [string]$o.Preset }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            $acc = if ($o.Accent) { [string]$o.Accent } elseif ($o.Look -and $o.Look.Accent) { [string]$o.Look.Accent } else { '' }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($acc -match '^#[0-9A-Fa-f]{6}$') { $S.Accent = $acc }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.Lyrics) { $S.Lyrics = [bool]$o.Lyrics }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.Left) { $S.Left = [double]$o.Left; $S.Top = [double]$o.Top }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            $tg0 = [string]$o.Target; if ($tg0 -eq 'Other') { $tg0 = 'Master' } elseif ($tg0 -eq 'Spotify') { $tg0 = 'Media' }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($tg0 -in 'Master', 'Game', 'Chat', 'Media', 'Browser', 'Mic') { $S.Edit = $tg0 }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.AccentMode -eq 'Album') { $S.AccentMode = 'Album' }
            if ([string]$o.BgStyle -in 'album', 'dark', 'glass', 'color') { $S.BgStyle = [string]$o.BgStyle }
            if ([string]$o.BgColor -match '^#[0-9A-Fa-f]{6}$') { $S.BgColor = [string]$o.BgColor }
            if ($o.BgOpacity) { $S.BgOpacity = [Math]::Min(1.0, [Math]::Max(0.3, [double]$o.BgOpacity)) }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Mini) { $S.Mini = $true }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Font) { $S.Font = [string]$o.Font }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.BeatFx) { $S.BeatFx = [bool]$o.BeatFx }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.ShowBpm) { $S.ShowBpm = [bool]$o.ShowBpm }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.LyricColor) { $S.LyricColor = [string]$o.LyricColor }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            foreach ($sk in $SetBools) { if ($null -ne $o.$sk) { $S[$sk] = [bool]$o.$sk } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.FoldMs -in 450, 900, 2000) { $S.FoldMs = [int]$o.FoldMs }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            foreach ($dk in 'OpenDir', 'EqSide', 'LogoLyricSide') { if ([string]$o.$dk -in 'auto', 'down', 'up', 'left', 'right', 'above', 'below') { $S[$dk] = [string]$o.$dk } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            # the lyric timing nudge was removed: lyrics always run on time now
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.LogoStyle -in 'solid', 'glass', 'neon', 'clear') { $S.LogoStyle = [string]$o.LogoStyle }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.LogoColor -match '^(album|accent|#[0-9A-Fa-f]{6})$') { $S.LogoColor = [string]$o.LogoColor }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.LogoGrad) { $S.LogoGrad = [bool]$o.LogoGrad }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.LogoOpacity) { $S.LogoOpacity = [Math]::Min(1.0, [Math]::Max(0.2, [double]$o.LogoOpacity)) }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.LogoGlow -in 'off', 'soft', 'strong') { $S.LogoGlow = [string]$o.LogoGlow }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.LogoShadow) { $S.LogoShadow = [bool]$o.LogoShadow }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.PulseMode -in 'tempo', 'music') { $S.PulseMode = [string]$o.PulseMode }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.LogoDesign -in 'unmusique', 'amor', 'vanille', 'ciao', 'sisterhood', 'sisterbrow') { $S.LogoDesign = [string]$o.LogoDesign }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.LogoColor -eq 'design') { $S.LogoColor = 'design' }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.LogoColorBy) { foreach ($lc0 in $o.LogoColorBy.PSObject.Properties) { if ([string]$lc0.Value -match '^(album|accent|design|#[0-9A-Fa-f]{6})$') { $S.LogoColorBy[[string]$lc0.Name] = [string]$lc0.Value } } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.CommAuthor) { $S.CommAuthor = [string]$o.CommAuthor }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.AppEqSeen) { $S.AppEqSeen = $true }
            if ($o.CableAsked) { $S.CableAsked = $true }
            if ($o.StreamMode) { $S.StreamMode = $true }
            if ($null -ne $o.StreamAuto) { $S.StreamAuto = [bool]$o.StreamAuto }
            if ($null -ne $o.EngineInDiscord) { $S.EngineInDiscord = [bool]$o.EngineInDiscord }
            if ($o.StreamByAuto) { $S.StreamByAuto = $true }
            if ($o.Direct) { foreach ($pq in $o.Direct.PSObject.Properties) { $S.Direct[$pq.Name] = [bool]$pq.Value } }
            if ($o.RebootFor) { $S.RebootFor = [string]$o.RebootFor }
            if ($o.ChannelsDeclined) { $S.ChannelsDeclined = $true }
            if ($o.UserPicked) { $S.UserPicked = @{}; foreach ($pq in $o.UserPicked.PSObject.Properties) { if ($pq.Name -match '^medal' -and [string]$pq.Value -eq 'Game') { continue }; $S.UserPicked[$pq.Name] = [string]$pq.Value } }
            if ($o.CardH) { $S.CardH = [int]$o.CardH }
            if ($o.ChatFixed) { $S.ChatFixed = @{}; foreach ($pq in $o.ChatFixed.PSObject.Properties) { if ($pq.Value) { $S.ChatFixed[$pq.Name] = $true } } }
            if ($o.ChanOff) { $S.ChanOff = @{}; foreach ($pq in $o.ChanOff.PSObject.Properties) { if ($pq.Value) { $S.ChanOff[$pq.Name] = $true } } }
            if ($o.NameSkip) { $S.NameSkip = [string]$o.NameSkip }
            if ($o.LastGreet) { $S.LastGreet = [string]$o.LastGreet }
            if ($o.RenamePending) { $S.RenamePending = $true }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        # channels (older versions: per-app EQ / Game & Chat outputs carry over)
        try {
            $S.Channels = [bool]($o.Channels -or $o.PerApp -or $o.ChatMix)
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            foreach ($rk in 'RouteGame', 'RouteChat', 'RouteMedia', 'RouteBrowser', 'RouteAux', 'RouteMic', 'MicIn', 'OutId', 'OutGame', 'OutChat', 'OutMedia', 'OutBrowser', 'OutAux') { if ($o.$rk) { $S[$rk] = [string]$o.$rk } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if (-not $S.RouteMedia -and $o.RouteSpotify) { $S.RouteMedia = [string]$o.RouteSpotify }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            $S.AuxDefault = $false   # the Aux channel was removed
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.AutoSort) { $S.AutoSort = [bool]$o.AutoSort }
        $S.SpareOuts = $false   # spare outputs are no longer used as cables
        if ($o.MutedSpares) { foreach ($ms in $o.MutedSpares.PSObject.Properties) { $S.MutedSpares[[string]$ms.Name] = [int]$ms.Value } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.AppMap) { foreach ($ap in $o.AppMap.PSObject.Properties) { $S.AppMap[[string]$ap.Name] = [string]$ap.Value } }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.BtnStyle -in 'soft', 'dark', 'light', 'outline', 'accent') { $S.BtnStyle = [string]$o.BtnStyle }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ([string]$o.BtnStrength -in 'subtle', 'normal', 'strong') { $S.BtnStrength = [string]$o.BtnStrength }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($null -ne $o.BtnShadow) { $S.BtnShadow = [bool]$o.BtnShadow }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.LogoScale) { $S.LogoScale = [Math]::Min(2.2, [Math]::Max(0.5, [double]$o.LogoScale)) }
            if ($null -ne $o.LogoHomeX -and $null -ne $o.LogoHomeY) { $S.LogoHomeX = [double]$o.LogoHomeX; $S.LogoHomeY = [double]$o.LogoHomeY }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.LyricSize) { $S.LyricSize = [Math]::Min(1.5, [Math]::Max(0.7, [double]$o.LyricSize)) }
            if ($null -ne $o.WelcomeMsg) { $S.WelcomeMsg = [string]$o.WelcomeMsg }
            if ($null -ne $o.WelcomeSub) { $S.WelcomeSub = [string]$o.WelcomeSub }
            if ([string]$o.WelcomeLayout -in 'card', 'center', 'minimal') { $S.WelcomeLayout = [string]$o.WelcomeLayout }
            if ([string]$o.WelcomeBg -in 'accent', 'profile', 'dark', 'glass') { $S.WelcomeBg = [string]$o.WelcomeBg }
            if ($o.WelcomeSecs) { $S.WelcomeSecs = [Math]::Min(8.0, [Math]::Max(1.0, [double]$o.WelcomeSecs)) }
            if ($o.Prof) { foreach ($pk in 'Display', 'User', 'Bio', 'Artist', 'Link', 'Color', 'Avatar', 'AvatarUrl', 'Published') { if ($null -ne $o.Prof.$pk) { $S.Prof[$pk] = [string]$o.Prof.$pk } } }
            if ($o.LyricOpacity) { $S.LyricOpacity = [Math]::Min(1.0, [Math]::Max(0.1, [double]$o.LyricOpacity)) }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Scale) { $S.Scale = [Math]::Min([double]1.8, [Math]::Max([double]0.7, [double]$o.Scale)) }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
        try {
            if ($o.Profiles) {
                # each channel's own EQ, boost, preset, volume, mute and on/off; older versions had All audio / Spotify / Browser
                $S.Profiles = @{}
                $from = @{ Master = @('Master', 'Other'); Game = @('Game'); Chat = @('Chat'); Media = @('Media', 'Spotify'); Browser = @('Browser'); Aux = @('Aux'); Mic = @('Mic') }
                foreach ($pn in $from.Keys) {
                    foreach ($src in $from[$pn]) {
                        $po = $o.Profiles.$src
                        if ($po -and @($po.Gains).Count -eq 10) {
                            $S.Profiles[$pn] = @{ Gains = [double[]]@($po.Gains); Bass = [bool]$po.Bass; Preset = [string]$po.Preset
                                                  Preamp = [Math]::Min($PRE_TOP, [Math]::Max($PRE_MIN, [double]$po.Preamp))
                                                  Vol = $(if ($null -ne $po.Vol) { [Math]::Max(0.0, [Math]::Min(1.0, [double]$po.Vol)) } else { 1.0 })
                                                  Mute = [bool]$po.Mute; On = $(if ($null -ne $po.On) { [bool]$po.On } elseif ($pn -eq 'Master') { [bool]$S.Enabled } else { $true }) }
                            break
                        }
                    }
                }
            }
        } catch { $LoadErrs += ($_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
    }
    $StateLoaded = $true
} catch { $LoadErrs += $_.Exception.Message }
if ($LoadErrs.Count) { try { Write-Log 'settings' ('some settings used defaults: ' + ($LoadErrs -join ' | ')) } catch {} }
# first run (or an older version): every app starts with the current EQ
function New-ChanProfile { return @{ Gains = [double[]](0, 0, 0, 0, 0, 0, 0, 0, 0, 0); Bass = $false; Preset = 'Flat'; Preamp = 0.0; Vol = 1.0; Mute = $false; On = $true } }
if (-not $S.Profiles) { $S.Profiles = @{} }
if (-not $S.Profiles['Master']) { $S.Profiles['Master'] = @{ Gains = [double[]]$S.Gains.Clone(); Bass = $S.Bass; Preset = $S.Preset; Preamp = $S.Preamp; Vol = 1.0; Mute = $false; On = [bool]$S.Enabled } }
foreach ($pn in 'Game', 'Chat', 'Media', 'Browser', 'Aux', 'Mic') { if (-not $S.Profiles[$pn]) { $S.Profiles[$pn] = New-ChanProfile } }
# 0% means silent, but only for now: Unmusique never starts up silent, a channel left at 0% comes back at 100%
foreach ($pk0 in @($S.Profiles.Keys)) { try { if ([double]$S.Profiles[$pk0].Preamp -le -99) { $S.Profiles[$pk0].Preamp = 0.0 } } catch {} }
if ([double]$S.Preamp -le -99) { $S.Preamp = 0.0 }
# channel bars are meters now: fold any old channel volume into that channel's amp so nothing gets louder or quieter
foreach ($pk0 in @($S.Profiles.Keys)) { try {
    $pv0 = $S.Profiles[$pk0]; $v0 = [double]$pv0.Vol
    if ($null -ne $pv0.Vol -and $v0 -lt 0.999) { $pv0.Preamp = [Math]::Max(-60.0, [double]$pv0.Preamp + 20 * [Math]::Log10([Math]::Max(0.001, $v0))); $pv0.Vol = 1.0 }
} catch {} }
# the editor starts on the channel you picked last time
$S.Gains = [double[]]$S.Profiles[$S.Edit].Gains.Clone(); $S.Bass = $S.Profiles[$S.Edit].Bass
$S.Preset = $S.Profiles[$S.Edit].Preset; $S.Preamp = $S.Profiles[$S.Edit].Preamp; $S.Enabled = [bool]$S.Profiles[$S.Edit].On
try {
    $j = Read-Text $PresetPath
    $pj = $null; if ($j) { try { $pj = @($j | ConvertFrom-Json) } catch {} }
    if ($null -eq $pj) { $jb = Read-Text ($PresetPath + '.backup'); if ($jb) { try { $pj = @($jb | ConvertFrom-Json) } catch {} } }
    if ($pj) { foreach ($p in $pj) {
        if ($p.Name -and @($p.Gains).Count -eq 10) { $UserPresets[[string]$p.Name] = @{ Gains = [double[]]@($p.Gains); Bass = [bool]$p.Bass } }
    } }
} catch {}

function F([double]$x) { ([Math]::Round($x, 2)).ToString('0.##', $inv) }

function Sync-Edit {
    if ($S.Tween) { return }   # mid-morph values aren't real settings yet
    $pr0 = $S.Profiles[$S.Edit]
    $S.Profiles[$S.Edit] = @{ Gains = [double[]]$S.Gains.Clone(); Bass = $S.Bass; Preset = $S.Preset; Preamp = $S.Preamp; On = [bool]$S.Enabled
                              Vol = $(if ($pr0) { [double]$pr0.Vol } else { 1.0 }); Mute = $(if ($pr0) { [bool]$pr0.Mute } else { $false }) }
}

function Save-All { Apply-Eq; Save-State }
# Equalizer APO's own sample setup ("Preamp: -6 dB" and example.txt's bass boost at the top of its config.txt, left
# there by its installer) makes everything quieter than without it. If it's still there, undo it exactly, for every
# device (the opposite preamp, and the same filters with the opposite gain cancel out)
$ApoSample = @{ At = [DateTime]::MinValue; Lines = @() }
function Apo-SampleUndo {
    if (([DateTime]::Now - $ApoSample.At).TotalSeconds -lt 30) { return $ApoSample.Lines }
    $out = @()
    try {
        if ($apoDir) {
            $cfg0 = Read-Text (Join-Path $apoDir 'config.txt')
            if ($cfg0 -match '\A\s*Preamp:\s*-6 dB\s*\r?\n\s*Include:\s*example\.txt\s*\r?\n') {
                $out += '# Equalizer APO''s sample settings (6 dB quieter + example.txt) undone, so sound is as loud as without it'
                $out += 'Preamp: 6 dB'
                foreach ($ln in ((Read-Text (Join-Path $apoDir 'example.txt')) -split "\r?\n")) {
                    $mf = [regex]::Match($ln, '^\s*Filter\s*\d*:\s*ON\s+PK\s+Fc\s+([\d.,]+)\s*Hz\s+Gain\s+(-?[\d.,]+)\s*dB\s+Q\s+([\d.,]+)')
                    if ($mf.Success) {
                        $fc = [double]::Parse($mf.Groups[1].Value.Replace(',', '.'), $inv); $gn = [double]::Parse($mf.Groups[2].Value.Replace(',', '.'), $inv); $q = [double]::Parse($mf.Groups[3].Value.Replace(',', '.'), $inv)
                        $out += ('Filter: ON PK Fc ' + (F $fc) + ' Hz Gain ' + (F (-$gn)) + ' dB Q ' + (F $q))
                    }
                }
            }
        }
    } catch { $out = @() }
    $ApoSample.Lines = $out; $ApoSample.At = [DateTime]::Now
    return $out
}
$LastApoText = $null
function Apply-Eq {
    Sync-Edit
    # with channels: Master shapes the final output. Kept simple: the EQ in use follows what's playing, with Master's
    # volume / mute (your overall volume) on top
    if ($S.Channels -or -not $S.Active -or -not $S.Profiles[[string]$S.Active]) { $S.Active = 'Master' }
    $pr = $S.Profiles[[string]$S.Active]
    $mst = $S.Profiles['Master']
    # Master: the final output, on your speakers. Its volume / mute ride on the preamp so channels keep their own settings.
    $lines = @('# Unmusique - generated by the app, changes here get overwritten', '# Master channel (Game / Chat / Media / Aux / Mic run in Unmusique itself when channel audio is on)')
    $mdb = $(if ($mst.Mute -or [double]$mst.Vol -le 0.001) { -150.0 } else { 20 * [Math]::Log10([double]$mst.Vol) })
    if ($S.Active -ne 'Master') { $mdb = $(if ($pr.Mute -or [double]$pr.Vol -le 0.001 -or $mdb -le -149) { -150.0 } else { $mdb + 20 * [Math]::Log10([double]$pr.Vol) }) }
    # Master is for what you hear: only your real speakers / headphones, never a cable or a microphone
    # (Equalizer APO may also be on a cable, and then Master's volume and EQ would reach your mic through it)
    $devG = ''
    try { if ($S.Channels -and (Load-Router)) { $ph0 = Get-Physical; if ($ph0 -match '(\{[0-9a-fA-F-]{36}\})$') { $devG = $Matches[1] } } } catch {}
    $lines += @(Apo-SampleUndo)
    if ($devG) { $lines += ('Device: ' + $devG) }
    # the EQs that shape what you hear: Master always; kept simple, the Spotify / Browser EQ is added on top while
    # that app plays (so Master really is "everything", like with channels)
    $layers = @($mst); if ($S.Active -ne 'Master') { $layers += $pr }
    # Game played straight to your speakers: its EQ / preamp / bass go into Equalizer APO itself while a game is
    # playing, so there's no delay at all (they shape everything you hear during that time)
    if ($S.Channels -and (Is-Direct 'Game') -and $GameLive -and $S.Profiles['Game']) { $layers += $S.Profiles['Game'] }
    $pre = $mdb
    foreach ($lyr in $layers) { if ($lyr.On) { $pre += [double]$lyr.Preamp } }
    if ([Math]::Abs($pre) -gt 0.01) { $lines += 'Preamp: ' + (F $pre) + ' dB' }
    foreach ($lyr in $layers) {
        if (-not $lyr.On) { continue }
        for ($i = 0; $i -lt 10; $i++) {
            if ([Math]::Abs($lyr.Gains[$i]) -gt 0.001) {
                $lines += 'Filter: ON PK Fc ' + (F $Freqs[$i]) + ' Hz Gain ' + (F $lyr.Gains[$i]) + ' dB Q ' + (F $BandQ)
            }
        }
        if ($lyr.Bass) { $lines += "Filter: ON LS Fc $BassFc Hz Gain $BassGain dB" }
    }
    if ($devG) { $lines += 'Device: all' }
    # only write (and so make Equalizer APO reload, which briefly cuts all audio) when the text actually changes.
    # e.g. a flat Game EQ turning on/off with a game produces the same config, so it no longer cuts your audio.
    $apoTxt = ($lines -join "`r`n") + "`r`n"
    if ($apoTxt -ne $LastApoText) {
        try { [IO.File]::WriteAllText($boostPath, $apoTxt, [Text.Encoding]::ASCII); $script:LastApoText = $apoTxt } catch {}
    }
    try { Push-AllEq } catch {}
    if ($gameCompSoon -and $S.Channels) { $gameCompSoon.Stop(); $gameCompSoon.Start() }
}
function Save-State {
    try {
        $st = @{ Preamp = $S.Preamp; Gains = $S.Gains; Bass = $S.Bass; Enabled = $S.Enabled; Preset = $S.Preset
           Accent = $S.Accent; Lyrics = $S.Lyrics; Left = $window.Left; Top = (Get-NormTop); Target = $S.Edit; Profiles = $S.Profiles; AccentMode = $S.AccentMode; Scale = $S.Scale; Mini = [bool]$MiniOn; Font = [string]$S.Font; BeatFx = [bool]$S.BeatFx; ShowBpm = [bool]$S.ShowBpm; LyricColor = [string]$S.LyricColor }
        foreach ($sk in $SetBools) { $st[$sk] = [bool]$S[$sk] }
        $st.FoldMs = [int]$S.FoldMs; $st.LyricSize = [double]$S.LyricSize; $st.LyricOpacity = [double]$S.LyricOpacity; foreach ($wk in 'WelcomeMsg', 'WelcomeSub', 'WelcomeLayout', 'WelcomeBg', 'BgStyle', 'BgColor') { $st[$wk] = [string]$S[$wk] }; $st.BgOpacity = [double]$S.BgOpacity; $st.WelcomeSecs = [double]$S.WelcomeSecs; $st.Prof = $S.Prof; $st.LogoScale = [double]$S.LogoScale; $st.LogoHomeX = $S.LogoHomeX; $st.LogoHomeY = $S.LogoHomeY; $st.LyricShift = [double]$S.LyricShift; $st.LogoStyle = $S.LogoStyle; $st.LogoColor = $S.LogoColor; $st.LogoGrad = [bool]$S.LogoGrad; $st.LogoOpacity = [double]$S.LogoOpacity; $st.LogoGlow = $S.LogoGlow; $st.LogoShadow = [bool]$S.LogoShadow; $st.PulseMode = $S.PulseMode; $st.LogoDesign = [string]$S.LogoDesign; $st.LogoColorBy = $S.LogoColorBy; $st.CommAuthor = [string]$S.CommAuthor; $st.AppEqSeen = [bool]$S.AppEqSeen; $st.CableAsked = [bool]$S.CableAsked; $st.StreamMode = [bool]$S.StreamMode; $st.StreamAuto = [bool]$S.StreamAuto; $st.EngineInDiscord = [bool]$S.EngineInDiscord; $st.StreamByAuto = [bool]$S.StreamByAuto; $st.Direct = $S.Direct; $st.RebootFor = [string]$S.RebootFor; $st.ChannelsDeclined = [bool]$S.ChannelsDeclined; $st.UserPicked = $S.UserPicked; $st.CardH = [int]$S.CardH; $st.ChatFixed = $S.ChatFixed; $st.ChanOff = $S.ChanOff; $st.NameSkip = [string]$S.NameSkip; $st.LastGreet = [string]$S.LastGreet; $st.RenamePending = [bool]$S.RenamePending; $st.Channels = [bool]$S.Channels; foreach ($rk in 'RouteGame', 'RouteChat', 'RouteMedia', 'RouteBrowser', 'RouteAux', 'RouteMic', 'MicIn', 'OutId', 'OutGame', 'OutChat', 'OutMedia', 'OutBrowser', 'OutAux') { $st[$rk] = [string]$S[$rk] }; $st.AuxDefault = [bool]$S.AuxDefault; $st.AutoSort = [bool]$S.AutoSort; $st.SpareOuts = [bool]$S.SpareOuts; $st.MutedSpares = $S.MutedSpares; $st.AppMap = $S.AppMap; $st.BtnStyle = [string]$S.BtnStyle; $st.BtnStrength = [string]$S.BtnStrength; $st.BtnShadow = [bool]$S.BtnShadow; $st.OpenDir = $S.OpenDir; $st.EqSide = $S.EqSide; $st.LogoLyricSide = $S.LogoLyricSide
        $st.Schema = 3
        Write-SafeJson $StatePath $StateBak ($st | ConvertTo-Json -Depth 5)
    } catch { try { Write-Log 'settings' ('could not save: ' + $_.Exception.Message) } catch {} }
}
# write a settings file safely: to a temp file first, then swap it in, keeping the previous good copy as a backup.
# A crash or power cut mid-save can't leave a half-written (and so "reset") file behind.
function Write-SafeJson([string]$path, [string]$bak, [string]$json) {
    if (-not $StateLoaded -or [string]::IsNullOrWhiteSpace($json)) { return }
    $tmp = $path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, $bak) } else { [IO.File]::Move($tmp, $path) }
}

function Save-Presets {
    $arr = @()
    foreach ($k in $UserPresets.Keys) { $arr += @{ Name = $k; Gains = $UserPresets[$k].Gains; Bass = $UserPresets[$k].Bass } }
    try { Write-SafeJson $PresetPath ($PresetPath + '.backup') (ConvertTo-Json -InputObject $arr -Depth 4) } catch {}
}

# ------------------------------------------------------------------ UI
$ErrorActionPreference = 'Continue'   # a hiccup inside an event handler must never close the widget
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Unmusique" Width="372" Height="620" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" Topmost="True" ShowInTaskbar="True"
        FontFamily="Segoe UI Variable Display, Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <!-- tooltips: dark rounded glass that fades and rises in, instead of the plain white box -->
    <Style TargetType="ToolTip">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Placement" Value="Top"/>
      <Setter Property="VerticalOffset" Value="-2"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border x:Name="tb" Margin="12" CornerRadius="10" Background="#F2141217" BorderBrush="#30FFFFFF" BorderThickness="1"
                  Padding="11,7" MaxWidth="270" Opacity="0" RenderTransformOrigin="0.5,1">
            <Border.RenderTransform><TransformGroup><ScaleTransform x:Name="ts" ScaleX="0.96" ScaleY="0.96"/><TranslateTransform x:Name="tt" Y="5"/></TransformGroup></Border.RenderTransform>
            <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.55" Color="#000000"/></Border.Effect>
            <ContentPresenter TextElement.Foreground="#ECECF2" TextElement.FontSize="11.5" TextElement.FontWeight="SemiBold">
              <ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsOpen" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="tb" Storyboard.TargetProperty="Opacity" From="0" To="1" Duration="0:0:0.16"/>
                <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="Y" From="5" To="0" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleX" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleY" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <LinearGradientBrush x:Key="Chrome" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#FFFFFF" Offset="0"/>
      <GradientStop Color="#DDDDE6" Offset="0.42"/>
      <GradientStop Color="#8A8A96" Offset="0.52"/>
      <GradientStop Color="#D2D2DC" Offset="0.74"/>
      <GradientStop Color="#FFFFFF" Offset="1"/>
    </LinearGradientBrush>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>

    <Style x:Key="Round" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#ECECF2"/>
      <Setter Property="Background" Value="#1FFFFFFF"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="Width" Value="34"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
              <Ellipse Fill="{TemplateBinding Background}"/>
              <Ellipse Stroke="{TemplateBinding BorderBrush}" StrokeThickness="1.5"/>
              <Ellipse x:Name="h" Fill="#24FFFFFF" Opacity="0"/>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.3"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.88" Duration="0:0:0.08"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.88" Duration="0:0:0.08"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.22"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.22"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Chip" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#E4E4EC"/>
      <Setter Property="Background" Value="#1FFFFFFF"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,6,7"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border CornerRadius="14" Background="{TemplateBinding Background}" BorderBrush="#22FFFFFF" BorderThickness="1"/>
              <Border x:Name="h" CornerRadius="14" Background="#1CFFFFFF" Opacity="0"/>
              <ContentPresenter Margin="12,6" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.3"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid x:Name="WinGrid">
    <!-- the widget: a pill that grows into a card -->
    <Border x:Name="Shell" Width="300" Height="60" CornerRadius="20" HorizontalAlignment="Left" VerticalAlignment="Top"
            Margin="26,22,0,0" BorderThickness="1" Opacity="0">
      <Border.BorderBrush>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
          <GradientStop Color="#55FFFFFF" Offset="0"/>
          <GradientStop Color="#14FFFFFF" Offset="0.5"/>
          <GradientStop Color="#30FFFFFF" Offset="1"/>
        </LinearGradientBrush>
      </Border.BorderBrush>
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
          <GradientStop Color="#F2161519" Offset="0"/>
          <GradientStop Color="#F70B0B0E" Offset="1"/>
        </LinearGradientBrush>
      </Border.Background>
      <Border.Effect><DropShadowEffect BlurRadius="26" ShadowDepth="6" Opacity="0.55" Color="#000000"/></Border.Effect>

      <Grid x:Name="ShellClip">
        <!-- the album art itself, hugely blurred, as the widget's background -->
        <Image x:Name="Backdrop2" Stretch="UniformToFill" Opacity="0" RenderOptions.BitmapScalingMode="HighQuality"/>
        <Image x:Name="Backdrop" Stretch="UniformToFill" Opacity="0" RenderOptions.BitmapScalingMode="HighQuality"/>
        <Border x:Name="Shade" Opacity="0">
          <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
              <GradientStop Color="#8C0B0B0E" Offset="0"/>
              <GradientStop Color="#B80B0B0E" Offset="0.55"/>
              <GradientStop Color="#D90B0B0E" Offset="1"/>
            </LinearGradientBrush>
          </Border.Background>
        </Border>
        <!-- colour taken from the album art, laid softly over the black glass -->
        <Border x:Name="Tint" Opacity="0">
          <Border.Background>
            <RadialGradientBrush Center="0.3,0.1" GradientOrigin="0.3,0.05" RadiusX="1.1" RadiusY="0.9">
              <GradientStop x:Name="TintA" Color="#55302028" Offset="0"/>
              <GradientStop x:Name="TintB" Color="#00302028" Offset="1"/>
            </RadialGradientBrush>
          </Border.Background>
        </Border>

        <!-- the full EQ slides out of here, as part of this same panel -->
        <Grid x:Name="WingHost" HorizontalAlignment="Left" VerticalAlignment="Top"/>

        <!-- PILL -->
        <Grid x:Name="PillLayer" Width="300" Height="60" HorizontalAlignment="Left" VerticalAlignment="Top">
          <Border x:Name="PillArtBox" Width="42" Height="42" CornerRadius="10" HorizontalAlignment="Left" Margin="9,0,0,0" ClipToBounds="True">
            <Border.Background><ImageBrush x:Name="PillArt" Stretch="UniformToFill"/></Border.Background>
          </Border>
          <Ellipse x:Name="UpdDot" Width="11" Height="11" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="44,5,0,0" Visibility="Collapsed"
                   Fill="#FF3B4E" Stroke="#161519" StrokeThickness="2" IsHitTestVisible="False">
            <Ellipse.Effect><DropShadowEffect x:Name="UpdDotGlow" BlurRadius="8" ShadowDepth="0" Color="#FF3B4E" Opacity="0.9"/></Ellipse.Effect>
          </Ellipse>
          <StackPanel VerticalAlignment="Center" Margin="62,0,70,0">
            <TextBlock x:Name="PillTitle" Text="Nothing playing" Foreground="#F4F4F8" FontSize="13.5" FontWeight="Bold" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="PillArtist" Text="Unmusique" Foreground="#9C99A8" FontSize="12" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
          <Canvas x:Name="PillBars" Width="34" Height="22" HorizontalAlignment="Right" Margin="0,0,20,0"/>
        </Grid>

        <!-- CARD -->
        <Grid x:Name="CardLayer" Width="320" Height="468" HorizontalAlignment="Left" VerticalAlignment="Top" Opacity="0" IsHitTestVisible="False">
          <!-- player view -->
          <Grid x:Name="PlayerView">
            <Grid.RenderTransform><TranslateTransform x:Name="PlayerX"/></Grid.RenderTransform>
            <Border x:Name="ArtBox" Width="296" Height="176" CornerRadius="16" VerticalAlignment="Top" Margin="0,12,0,0" ClipToBounds="True" Background="#121216">
              <Grid>
                <Grid.Clip><RectangleGeometry Rect="0,0,296,176" RadiusX="16" RadiusY="16"/></Grid.Clip>
                <Image x:Name="ArtBack" Stretch="UniformToFill"/>
                <Image x:Name="ArtFront" Stretch="UniformToFill">
                  <Image.Effect><BlurEffect x:Name="ArtBlur" Radius="0" RenderingBias="Performance"/></Image.Effect>
                </Image>
                <Image x:Name="ArtMark" Width="110" Height="110" Opacity="0.85" RenderOptions.BitmapScalingMode="HighQuality"/>
                <Border x:Name="ArtShade">
                  <Border.Background>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                      <GradientStop Color="#66000000" Offset="0"/>
                      <GradientStop Color="#00000000" Offset="0.32"/>
                      <GradientStop Color="#00000000" Offset="0.5"/>
                      <GradientStop Color="#99000000" Offset="1"/>
                    </LinearGradientBrush>
                  </Border.Background>
                </Border>
                <Canvas x:Name="Viz" Height="70" VerticalAlignment="Bottom" Margin="12,0,12,10"/>
                <Grid x:Name="VideoLayer" Background="#000000" Opacity="0" Visibility="Collapsed" ToolTip="Double-click to open the browser" Panel.ZIndex="0">
                  <Image x:Name="VideoImg" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
                  <TextBlock x:Name="VideoStatus" Text="" Foreground="#C9C6D4" FontSize="12.5" FontWeight="SemiBold" TextWrapping="Wrap"
                             TextAlignment="Center" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="26,0"/>
                </Grid>
                <!-- what's playing it: Spotify, iTunes, SoundCloud (in Chrome), VLC... -->
                <!-- top left: what's playing it, and (for browser videos) the button to watch the video right here -->
                <StackPanel x:Name="SourceRow" Orientation="Horizontal" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="9,9,0,0">
                  <Border x:Name="SourceBadge" CornerRadius="13" Background="#8C0B0B0E" Height="30" Padding="11,0,12,0" Opacity="0">
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                      <TextBlock x:Name="SourceIcon" Text="&#xE8D6;" FontFamily="{StaticResource Icons}" FontSize="11.5" Foreground="#C9C6D4" VerticalAlignment="Center" Margin="0,0,7,0"/>
                      <TextBlock x:Name="SourceText" Text="" Foreground="#F4F4F8" FontSize="12" FontWeight="Bold" VerticalAlignment="Center" MaxWidth="120" TextTrimming="CharacterEllipsis"/>
                      <TextBlock x:Name="SourceSwitch" Text="&#xE70D;" FontFamily="{StaticResource Icons}" FontSize="9" Foreground="#C9C6D4" VerticalAlignment="Center" Margin="7,1,0,0" Visibility="Collapsed"/>
                    </StackPanel>
                  </Border>
                  <Button x:Name="VideoBtn" Style="{StaticResource Chip}" Background="#8C0B0B0E" Height="26" MinWidth="26" Margin="5,2,0,0" Padding="7,0,7,0" Visibility="Collapsed" VerticalAlignment="Top"
                          ToolTip="Watch this video right here in the card">
                    <StackPanel Orientation="Horizontal">
                      <TextBlock Text="&#xE714;" FontFamily="{StaticResource Icons}" FontSize="10.5" VerticalAlignment="Center"/>
                      <TextBlock x:Name="VideoBtnText" Text="" FontSize="11" FontWeight="Bold" VerticalAlignment="Center" Margin="0,0,0,0"/>
                    </StackPanel>
                  </Button>
                </StackPanel>
                <Button x:Name="ProfileBtn" Visibility="Collapsed" Style="{StaticResource Chip}" Background="#8C0B0B0E" HorizontalAlignment="Left" VerticalAlignment="Top"
                        Margin="9,9,0,0" ToolTip="Swap EQ: all audio, Spotify or browser">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock x:Name="ProfileIcon" Text="&#xE767;" FontFamily="{StaticResource Icons}" FontSize="11.5" VerticalAlignment="Center" Margin="0,0,7,0">
                      <TextBlock.RenderTransform><TranslateTransform x:Name="ProfileIconY"/></TextBlock.RenderTransform>
                    </TextBlock>
                    <TextBlock x:Name="ProfileText" Text="All audio" FontSize="12" FontWeight="Bold" VerticalAlignment="Center">
                      <TextBlock.RenderTransform><TranslateTransform x:Name="ProfileTextY"/></TextBlock.RenderTransform>
                    </TextBlock>
                    <TextBlock Text="&#xE8AB;" FontFamily="{StaticResource Icons}" FontSize="9" Foreground="#A9A6B4" VerticalAlignment="Center" Margin="7,1,0,0"/>
                  </StackPanel>
                </Button>
                <StackPanel x:Name="VideoTools" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,8,8">
                  <Button x:Name="HideBrowserBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE7B3;" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="Hide the browser (the video keeps playing here)"/>
                  <Button x:Name="PopOutBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE8A7;" Visibility="Collapsed" ToolTip="Pop the video out into its own player"/>
                </StackPanel>
                <StackPanel x:Name="ArtButtons" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,8,8,0">
                  <Button x:Name="EqBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE9E9;" Margin="0,0,8,0" ToolTip="Equalizer"/>
                  <Button x:Name="SetBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE713;" Margin="0,0,8,0" ToolTip="Settings: lyrics, colour and fonts"/>
                  <Button x:Name="MiniBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE921;" ToolTip="Minimize to the logo (click the logo to bring it back)"/>
                </StackPanel>
              </Grid>
            </Border>

            <StackPanel Margin="12,196,12,0" VerticalAlignment="Top">
              <TextBlock x:Name="CardLyric" Text="" Foreground="#C9C6D4" FontSize="13" FontWeight="SemiBold" HorizontalAlignment="Center"
                         TextTrimming="CharacterEllipsis" Height="19" TextAlignment="Center">
                <TextBlock.RenderTransform><TranslateTransform x:Name="CardLyricY"/></TextBlock.RenderTransform>
              </TextBlock>
              <TextBlock x:Name="CardTitle" Text="Nothing playing" FontSize="18" FontWeight="Bold" Foreground="{StaticResource Chrome}"
                         HorizontalAlignment="Center" TextTrimming="CharacterEllipsis" Margin="0,4,0,0">
                <TextBlock.Effect><DropShadowEffect BlurRadius="12" ShadowDepth="0" Color="#FFFFFF" Opacity="0.18"/></TextBlock.Effect>
              </TextBlock>
              <TextBlock x:Name="CardArtist" Text="Play something in Spotify, a browser or any player" Foreground="#9C99A8" FontSize="13"
                         HorizontalAlignment="Center" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>

              <Grid x:Name="SeekTrack" Height="20" Margin="0,12,0,0" Background="Transparent" Cursor="Hand">
                <Border x:Name="SeekBg" Height="4" CornerRadius="2" Background="#26FFFFFF" VerticalAlignment="Center"/>
                <Border x:Name="SeekFill" Height="4" CornerRadius="2" HorizontalAlignment="Left" VerticalAlignment="Center" Width="0" Background="{StaticResource Chrome}"/>
                <Ellipse x:Name="SeekThumb" Width="13" Height="13" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Center" Opacity="0" Margin="-6.5,0,0,0" RenderTransformOrigin="0.5,0.5">
                  <Ellipse.RenderTransform><ScaleTransform x:Name="SeekThumbScale" ScaleX="0.6" ScaleY="0.6"/></Ellipse.RenderTransform>
                  <Ellipse.Effect><DropShadowEffect BlurRadius="8" ShadowDepth="0" Opacity="0.5" Color="#000000"/></Ellipse.Effect>
                </Ellipse>
              </Grid>
              <Grid Margin="0,1,0,0">
                <TextBlock x:Name="PosText" Text="0:00" Foreground="#8E8B99" FontSize="11.5" FontWeight="SemiBold"/>
                <TextBlock x:Name="DurText" Text="0:00" Foreground="#8E8B99" FontSize="11.5" FontWeight="SemiBold" HorizontalAlignment="Right"/>
              </Grid>

              <Border CornerRadius="18" Background="#14FFFFFF" BorderBrush="#12FFFFFF" BorderThickness="1" Margin="0,10,0,0" Padding="10,7">
                <Grid>
                  <Grid HorizontalAlignment="Left">
                    <Button x:Name="ShuffleBtn" Style="{StaticResource Round}" Content="&#xE8B1;"/>
                    <!-- Spotify's Smart Shuffle: a little sparkle on the button -->
                    <Border x:Name="SmartBadge" Width="15" Height="15" CornerRadius="7.5" Background="#FFFFFF" HorizontalAlignment="Right" VerticalAlignment="Top"
                            Margin="0,-4,-4,0" Visibility="Collapsed" IsHitTestVisible="False">
                      <TextBlock Text="&#x2726;" FontSize="9" FontWeight="Bold" Foreground="#0C0B10" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-1,0,0"/>
                    </Border>
                  </Grid>
                  <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
                    <Button x:Name="PrevBtn" Style="{StaticResource Round}" Background="Transparent" Content="&#xE892;" FontSize="15"/>
                    <Button x:Name="PlayBtn" Style="{StaticResource Round}" Width="46" Height="46" Margin="14,0" FontSize="17" Foreground="#0C0B10" Background="{StaticResource Chrome}" Content="&#xE768;">
                      <Button.Effect><DropShadowEffect x:Name="PlayGlow" BlurRadius="20" ShadowDepth="0" Color="#FFFFFF" Opacity="0.3"/></Button.Effect>
                    </Button>
                    <Button x:Name="NextBtn" Style="{StaticResource Round}" Background="Transparent" Content="&#xE893;" FontSize="15"/>
                  </StackPanel>
                  <Grid HorizontalAlignment="Right">
                    <Button x:Name="RepeatBtn" Style="{StaticResource Round}" Content="&#xE8EE;"/>
                    <Border x:Name="RepeatBadge" Width="14" Height="14" CornerRadius="7" Background="#FFFFFF" HorizontalAlignment="Right" VerticalAlignment="Top"
                            Margin="0,-3,-3,0" Visibility="Collapsed" IsHitTestVisible="False">
                      <TextBlock Text="1" FontSize="9" FontWeight="Bold" Foreground="#0C0B10" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                  </Grid>
                </Grid>
              </Border>

              <Grid Margin="4,12,4,0">
                <TextBlock x:Name="MuteIcon" Text="&#xE74F;" FontFamily="{StaticResource Icons}" Foreground="#8E8B99" FontSize="13" VerticalAlignment="Center" HorizontalAlignment="Left" Cursor="Hand"/>
                <Grid x:Name="VolTrack" Height="20" Margin="26,0,26,0" Background="Transparent" Cursor="Hand">
                  <Border x:Name="VolBg" Height="5" CornerRadius="2.5" Background="#26FFFFFF" VerticalAlignment="Center"/>
                  <Border x:Name="VolFill" Height="5" CornerRadius="2.5" HorizontalAlignment="Left" VerticalAlignment="Center" Width="0"/>
                  <Ellipse x:Name="VolThumb" Width="13" Height="13" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Center" Opacity="0" Margin="-6.5,0,0,0" RenderTransformOrigin="0.5,0.5">
                    <Ellipse.RenderTransform><ScaleTransform x:Name="VolThumbScale" ScaleX="0.6" ScaleY="0.6"/></Ellipse.RenderTransform>
                    <Ellipse.Effect><DropShadowEffect BlurRadius="8" ShadowDepth="0" Opacity="0.5" Color="#000000"/></Ellipse.Effect>
                  </Ellipse>
                </Grid>
                <TextBlock Text="&#xE767;" FontFamily="{StaticResource Icons}" Foreground="#C9C6D4" FontSize="14" VerticalAlignment="Center" HorizontalAlignment="Right"/>
              </Grid>
              <TextBlock x:Name="VolLabel" Text="" Visibility="Collapsed"/>
              <!-- the bottom line: who made it, or (when there is one) the update pill in its place -->
              <Grid Margin="0,6,0,0" Height="24">
                <StackPanel x:Name="CreditRow" Orientation="Horizontal" HorizontalAlignment="Center" VerticalAlignment="Center">
                  <StackPanel.RenderTransform><TranslateTransform x:Name="CreditY"/></StackPanel.RenderTransform>
                  <TextBlock x:Name="CreditLead" Text="Unmusique, made by " Foreground="#5F5C69" FontSize="10.5"/>
                  <TextBlock x:Name="CreditName" Text="xarp" Foreground="#9C99A8" FontSize="10.5" FontWeight="Bold" TextDecorations="Underline" Cursor="Hand"/>
                </StackPanel>
                <Button FocusVisualStyle="{x:Null}" x:Name="UpdPill" Cursor="Hand" HorizontalAlignment="Center" VerticalAlignment="Center" Opacity="0" Visibility="Collapsed"
                        Background="#26FF3B4E" BorderBrush="#66FF3B4E" Foreground="#FFD0D5">
                  <Button.RenderTransform><TranslateTransform x:Name="UpdPillY"/></Button.RenderTransform>
                  <Button.Template>
                    <ControlTemplate TargetType="Button">
                      <Grid RenderTransformOrigin="0.5,0.5">
                        <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
                        <Border CornerRadius="12" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"/>
                        <Border x:Name="h" CornerRadius="12" Background="#14FFFFFF" Opacity="0"/>
                        <ContentPresenter Margin="9,3,12,3" VerticalAlignment="Center"/>
                      </Grid>
                      <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                          <Trigger.EnterActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
                          <Trigger.ExitActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.3"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
                        </Trigger>
                        <Trigger Property="IsPressed" Value="True">
                          <Trigger.EnterActions><BeginStoryboard><Storyboard>
                            <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.95" Duration="0:0:0.08"/>
                            <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.95" Duration="0:0:0.08"/>
                          </Storyboard></BeginStoryboard></Trigger.EnterActions>
                          <Trigger.ExitActions><BeginStoryboard><Storyboard>
                            <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2"/>
                            <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2"/>
                          </Storyboard></BeginStoryboard></Trigger.ExitActions>
                        </Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </Button.Template>
                  <StackPanel Orientation="Horizontal">
                    <Grid Width="15" Height="15" Margin="0,0,7,0" VerticalAlignment="Center">
                      <Rectangle x:Name="UpdMark" RenderTransformOrigin="0.5,0.5">
                        <Rectangle.Fill><SolidColorBrush x:Name="UpdMarkFill" Color="#FF3B4E"/></Rectangle.Fill>
                        <Rectangle.RenderTransform><RotateTransform x:Name="UpdMarkRot"/></Rectangle.RenderTransform>
                        <Rectangle.Effect><DropShadowEffect x:Name="UpdMarkGlow" BlurRadius="10" ShadowDepth="0" Color="#FF3B4E" Opacity="0.9"/></Rectangle.Effect>
                      </Rectangle>
                    </Grid>
                    <TextBlock x:Name="UpdPillText" Text="" FontSize="11.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                  </StackPanel>
                </Button>
              </Grid>
            </StackPanel>

            <!-- EQ page: a green "Recommended download" pill in the bottom line (like the update pill); opens Per-app EQ -->
            <Button x:Name="AppEqPill" FocusVisualStyle="{x:Null}" Cursor="Hand" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,9" Height="26" Visibility="Collapsed">
              <Button.RenderTransform><TranslateTransform x:Name="AppEqPillY"/></Button.RenderTransform>
              <Button.Template>
                <ControlTemplate TargetType="Button">
                  <Border x:Name="pb" CornerRadius="13" Background="#2A3DDC84" BorderBrush="#773DDC84" BorderThickness="1" Padding="9,0,11,0">
                    <ContentPresenter VerticalAlignment="Center"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="pb" Property="Background" Value="#443DDC84"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Button.Template>
              <StackPanel Orientation="Horizontal">
                <Rectangle x:Name="AppEqPillMark" Width="13" Height="13" Fill="#3DDC84" VerticalAlignment="Center" Margin="0,0,7,0">
                  <Rectangle.Effect><DropShadowEffect x:Name="AppEqPillGlow" BlurRadius="8" ShadowDepth="0" Color="#3DDC84" Opacity="0.9"/></Rectangle.Effect>
                </Rectangle>
                <TextBlock x:Name="AppEqPillText" Text="Recommended download" Foreground="#CFF7DE" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Center"/>
                <TextBlock Text="&#xE76C;" FontFamily="{StaticResource Icons}" FontSize="8.5" Foreground="#3DDC84" VerticalAlignment="Center" Margin="7,1,0,0"/>
              </StackPanel>
            </Button>
            <!-- the version you're on, tucked in the corner; click it for the logs of every change -->
            <StackPanel x:Name="LogsBtn" Orientation="Horizontal" HorizontalAlignment="Left" VerticalAlignment="Bottom" Margin="15,0,0,13"
                        Background="#01000000" Cursor="Hand">
              <TextBlock x:Name="LogsIcon" Text="&#xE81C;" FontFamily="{StaticResource Icons}" FontSize="9.5" Foreground="#4C4956" VerticalAlignment="Center" Margin="0,1,5,0"/>
              <TextBlock x:Name="VersionTag" Text="" Foreground="#4C4956" FontSize="10" FontWeight="SemiBold" VerticalAlignment="Center"/>
            </StackPanel>
            <!-- info: every keybind and mouse trick -->
            <Button x:Name="InfoBtn" Style="{StaticResource Round}" Width="24" Height="24" FontSize="11" Content="&#xE946;" Background="#14FFFFFF"
                    HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,12,10" ToolTip="Keys &amp; tips"/>
          </Grid>

          <!-- equalizer view -->
          <Grid x:Name="EqView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="EqX" X="40"/></Grid.RenderTransform>
            <StackPanel Margin="12,12,12,0">
              <Grid>
                <Button x:Name="BackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                <TextBlock Text="Equalizer" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center" Margin="44,0,0,0"/>
                <Button x:Name="EqExpandBtn" Style="{StaticResource Round}" Width="28" Height="28" FontSize="11" Content="&#xE740;" HorizontalAlignment="Right" Margin="0,0,54,0" ToolTip="Open the full EQ"/>
                <Border x:Name="EqSwitch" Width="44" Height="24" CornerRadius="12" HorizontalAlignment="Right" Cursor="Hand">
                  <Ellipse x:Name="EqKnob" Width="18" Height="18" HorizontalAlignment="Left" Margin="23,0,0,0"/>
                </Border>
              </Grid>
              <StackPanel Orientation="Horizontal" Margin="4,14,0,0">
                <Ellipse x:Name="EqDot" Width="7" Height="7" Fill="#7CF2A6" VerticalAlignment="Center" Margin="0,0,7,0"/>
                <TextBlock x:Name="EqStatus" Text="" Foreground="#A9A6B4" FontSize="12" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
              <!-- which EQ you're editing: all three stay saved and play at once -->
              <Border CornerRadius="15" Background="#14FFFFFF" BorderBrush="#12FFFFFF" BorderThickness="1" Margin="0,10,0,0" Padding="3" HorizontalAlignment="Stretch">
                <UniformGrid x:Name="EqTargets" Rows="1" Columns="6"/>
              </Border>
              <!-- the selected channel: its name, mute and volume (with a live level meter) -->
              <Grid x:Name="EqChanRow" Margin="4,8,2,0" Height="26"/>
              <Grid Margin="0,8,0,0" Height="132">
                <Border CornerRadius="14" Background="#12FFFFFF" BorderBrush="#10FFFFFF" BorderThickness="1" ClipToBounds="True">
                  <Canvas x:Name="Graph" Background="Transparent" ClipToBounds="True"/>
                </Border>
              </Grid>
              <Grid Margin="2,14,2,0">
                <TextBlock Text="Preamp" Foreground="#D9D7E2" FontSize="12.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                <Grid x:Name="PreTrack" Height="20" Margin="62,0,76,0" Background="Transparent" Cursor="Hand">
                  <Border x:Name="PreBg" Height="4" CornerRadius="2" Background="#26FFFFFF" VerticalAlignment="Center"/>
                  <Border x:Name="PreFill" Height="4" CornerRadius="2" HorizontalAlignment="Left" VerticalAlignment="Center" Width="0" Background="{StaticResource Chrome}"/>
                  <Ellipse x:Name="PreThumb" Width="16" Height="16" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Center" Margin="-8,0,0,0" RenderTransformOrigin="0.5,0.5">
                    <Ellipse.RenderTransform><ScaleTransform x:Name="PreThumbScale" ScaleX="1" ScaleY="1"/></Ellipse.RenderTransform>
                    <Ellipse.Effect><DropShadowEffect BlurRadius="8" ShadowDepth="0" Opacity="0.5" Color="#000000"/></Ellipse.Effect>
                  </Ellipse>
                </Grid>
                <TextBlock x:Name="PreText" Text="+0.0 dB" Foreground="#D9D7E2" FontSize="12.5" FontWeight="SemiBold" HorizontalAlignment="Right" VerticalAlignment="Center"
                           Width="64" TextAlignment="Right"/>
              </Grid>
              <WrapPanel x:Name="Chips" Orientation="Horizontal" Margin="0,14,0,0"/>
              <Grid x:Name="SaveRow" Margin="0,10,0,0" Visibility="Collapsed">
                <TextBox x:Name="SaveName" Height="30" Padding="9,5" Background="#1AFFFFFF" Foreground="#E9E9F0" BorderBrush="#33FFFFFF"
                         CaretBrush="#FFFFFF" FontSize="12.5" VerticalContentAlignment="Center"/>
                <TextBlock x:Name="SaveHint" Text="Name your preset, then press Enter" Foreground="#77747F" FontSize="12" Margin="11,0,0,0"
                           VerticalAlignment="Center" IsHitTestVisible="False"/>
              </Grid>
            </StackPanel>
          </Grid>

          <!-- what's new (after an update) -->
          <Grid x:Name="NewsView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="NewsX" X="40"/></Grid.RenderTransform>
            <Grid Margin="14,12,8,10">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,6,0">
                <Button x:Name="NewsBackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="44,0,0,0">
                  <Rectangle x:Name="NewsMark" Width="18" Height="18" Fill="#5AA8FF" Margin="0,0,8,0">
                    <Rectangle.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="0" Color="#3B8EFF" Opacity="0.9"/></Rectangle.Effect>
                  </Rectangle>
                  <TextBlock x:Name="NewsTitle" Text="What's new" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center"/>
                </StackPanel>
              </Grid>
              <ScrollViewer Grid.Row="1" Margin="0,12,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <ScrollViewer.Resources>
                  <Style TargetType="ScrollBar">
                    <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
                    <Setter Property="Template"><Setter.Value>
                      <ControlTemplate TargetType="ScrollBar">
                        <Track x:Name="PART_Track" IsDirectionReversed="True">
                          <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                            <Border CornerRadius="2" Background="#408AC4FF" MinHeight="20"/>
                          </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                        </Track>
                      </ControlTemplate>
                    </Setter.Value></Setter>
                  </Style>
                </ScrollViewer.Resources>
                <StackPanel x:Name="NewsList" Margin="0,0,8,6"/>
              </ScrollViewer>
            </Grid>
          </Grid>

          <!-- keys & tips view -->
          <Grid x:Name="InfoView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="InfoX" X="40"/></Grid.RenderTransform>
            <Grid Margin="14,12,8,10">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,6,0">
                <Button x:Name="InfoBackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                <TextBlock Text="Keys &amp; tips" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center" Margin="44,0,0,0"/>
              </Grid>
              <ScrollViewer Grid.Row="1" Margin="0,12,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <ScrollViewer.Resources>
                  <Style TargetType="ScrollBar">
                    <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
                    <Setter Property="Template"><Setter.Value>
                      <ControlTemplate TargetType="ScrollBar">
                        <Track x:Name="PART_Track" IsDirectionReversed="True">
                          <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                            <Border CornerRadius="2" Background="#40FFFFFF" MinHeight="20"/>
                          </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                        </Track>
                      </ControlTemplate>
                    </Setter.Value></Setter>
                  </Style>
                </ScrollViewer.Resources>
                <StackPanel x:Name="InfoList" Margin="0,0,8,6"/>
              </ScrollViewer>
            </Grid>
          </Grid>

          <!-- per-app EQ: the green prompt that explains it simply and sets it up -->
          <Grid x:Name="AppEqView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="AppEqX" X="40"/></Grid.RenderTransform>
            <Grid Margin="14,12,8,10">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,6,0">
                <Button x:Name="AppEqBackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="44,0,0,0">
                  <Rectangle x:Name="AppEqMark" Width="18" Height="18" Fill="#3DDC84" Margin="0,0,8,0">
                    <Rectangle.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="0" Color="#3DDC84" Opacity="0.9"/></Rectangle.Effect>
                  </Rectangle>
                  <TextBlock Text="Per-app EQ" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center"/>
                </StackPanel>
              </Grid>
              <ScrollViewer x:Name="AppEqScroll" Grid.Row="1" Margin="0,12,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <ScrollViewer.Resources>
                  <Style TargetType="ScrollBar">
                    <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
                    <Setter Property="Template"><Setter.Value>
                      <ControlTemplate TargetType="ScrollBar">
                        <Track x:Name="PART_Track" IsDirectionReversed="True">
                          <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                            <Border CornerRadius="2" Background="#403DDC84" MinHeight="20"/>
                          </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                        </Track>
                      </ControlTemplate>
                    </Setter.Value></Setter>
                  </Style>
                </ScrollViewer.Resources>
                <StackPanel x:Name="AppEqList" Margin="0,0,8,6"/>
              </ScrollViewer>
            </Grid>
          </Grid>

          <!-- community presets view: EQ presets other Unmusique listeners published -->
          <Grid x:Name="CommView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="CommX" X="40"/></Grid.RenderTransform>
            <Grid Margin="14,12,8,10">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Grid Grid.Row="0" Margin="0,0,6,0">
                <Button x:Name="CommBackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                <StackPanel Margin="44,0,0,0" VerticalAlignment="Center">
                  <TextBlock Text="Community presets" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold"/>
                  <TextBlock x:Name="CommSub" Text="Shared by Unmusique listeners" Foreground="#C9A86A" FontSize="10.5" FontWeight="SemiBold"/>
                </StackPanel>
              </Grid>
              <ScrollViewer x:Name="CommScroll" Grid.Row="1" Margin="0,12,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <ScrollViewer.Resources>
                  <Style TargetType="ScrollBar">
                    <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
                    <Setter Property="Template"><Setter.Value>
                      <ControlTemplate TargetType="ScrollBar">
                        <Track x:Name="PART_Track" IsDirectionReversed="True">
                          <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                            <Border CornerRadius="2" Background="#40FFFFFF" MinHeight="20"/>
                          </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                        </Track>
                      </ControlTemplate>
                    </Setter.Value></Setter>
                  </Style>
                </ScrollViewer.Resources>
                <StackPanel x:Name="CommList" Margin="0,0,8,6"/>
              </ScrollViewer>
            </Grid>
          </Grid>

          <!-- settings view -->
          <Grid x:Name="SetView" Opacity="0" IsHitTestVisible="False">
            <Grid.RenderTransform><TranslateTransform x:Name="SetX" X="40"/></Grid.RenderTransform>
            <Grid Margin="14,12,8,10">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <StackPanel Grid.Row="0" Margin="0,0,6,0">
                <Grid>
                  <Button x:Name="SetBackBtn" Style="{StaticResource Round}" Content="&#xE76B;" HorizontalAlignment="Left"/>
                  <TextBlock Text="Settings" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center" Margin="44,0,0,0"/>
                </Grid>
                <!-- search: finds settings by name and by what they do -->
                <Border x:Name="SetSearchBox" CornerRadius="15" Height="32" Margin="0,10,0,0" Background="#14FFFFFF" BorderBrush="#16FFFFFF" BorderThickness="1">
                  <Grid>
                    <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" FontSize="12" Foreground="#8D8A98" VerticalAlignment="Center" Margin="12,1,0,0" IsHitTestVisible="False"/>
                    <TextBox x:Name="SetSearch" Background="Transparent" BorderThickness="0" Foreground="#ECECF2" CaretBrush="#FFFFFF" FontSize="12.5"
                             VerticalContentAlignment="Center" Margin="32,0,30,0" Padding="0"/>
                    <TextBlock x:Name="SetSearchHint" Text="Search settings" Foreground="#77747F" FontSize="12.5" VerticalAlignment="Center" Margin="33,0,0,1" IsHitTestVisible="False"/>
                    <Button x:Name="SetSearchClear" Style="{StaticResource Round}" Width="22" Height="22" FontSize="8" Content="&#xE711;" HorizontalAlignment="Right" Margin="0,0,5,0" Visibility="Collapsed" ToolTip="Clear the search"/>
                  </Grid>
                </Border>
              </StackPanel>
              <!-- the whole page scrolls, so nothing has to be squeezed -->
              <ScrollViewer x:Name="SetScroll" Grid.Row="1" Margin="0,12,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <ScrollViewer.Resources>
                  <Style TargetType="ScrollBar">
                    <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
                    <Setter Property="Template"><Setter.Value>
                      <ControlTemplate TargetType="ScrollBar">
                        <Track x:Name="PART_Track" IsDirectionReversed="True">
                          <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
                            <Border CornerRadius="2" Background="#40FFFFFF" MinHeight="20"/>
                          </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                        </Track>
                      </ControlTemplate>
                    </Setter.Value></Setter>
                  </Style>
                </ScrollViewer.Resources>
                <StackPanel x:Name="SetPage" Margin="0,0,8,6">
                  <TextBlock x:Name="SetNoMatch" Text="No settings match that. Try another word." Foreground="#8D8A98" FontSize="12" HorizontalAlignment="Center" Margin="0,24,0,0" Visibility="Collapsed"/>
                  <TextBlock x:Name="SetTopHead" Text="LYRICS &amp; COLOURS" Foreground="#77747F" FontSize="10.5" FontWeight="SemiBold" Margin="4,2,0,8"/>
                  <Border x:Name="SetTopCardBox" CornerRadius="14" Background="#10FFFFFF" BorderBrush="#12FFFFFF" BorderThickness="1" Padding="14,4">
                    <StackPanel x:Name="SetTopCard">
                  <Grid Height="44">
                    <StackPanel VerticalAlignment="Center">
                      <TextBlock Text="Lyrics" Foreground="#ECECF2" FontSize="13" FontWeight="SemiBold"/>
                      <TextBlock Text="Synced lyrics under the pill and on the card" Foreground="#77747F" FontSize="11"/>
                    </StackPanel>
                    <Button x:Name="LyricsBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE720;" HorizontalAlignment="Right" ToolTip="Lyrics on / off"/>
                  </Grid>
                  <Border Height="1" Background="#10FFFFFF"/>
                  <StackPanel Margin="0,10,0,8">
                    <TextBlock Text="Lyric colour" Foreground="#ECECF2" FontSize="13" FontWeight="SemiBold"/>
                    <TextBlock Text="White, the album cover's colour, or any colour" Foreground="#77747F" FontSize="11"/>
                    <WrapPanel x:Name="LyricSwatches" Margin="0,9,0,0"/>
                  </StackPanel>
                  <Border Height="1" Background="#10FFFFFF"/>
                  <Grid Height="44">
                    <StackPanel VerticalAlignment="Center">
                      <TextBlock Text="Accent colour" Foreground="#ECECF2" FontSize="13" FontWeight="SemiBold"/>
                      <TextBlock Text="Pick one, or match the album art" Foreground="#77747F" FontSize="11"/>
                    </StackPanel>
                    <Button x:Name="PaletteBtn" Style="{StaticResource Round}" Width="30" Height="30" Content="&#xE790;" HorizontalAlignment="Right" ToolTip="Accent colour"/>
                  </Grid>
                    </StackPanel>
                  </Border>
                  <Grid x:Name="SetFontHead" Margin="4,18,0,8">
                    <TextBlock Text="FONT" Foreground="#77747F" FontSize="10.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                    <TextBlock x:Name="SetPreview" Text="Aa" Foreground="#F4F4F8" FontSize="15" FontWeight="Bold" HorizontalAlignment="Right" TextTrimming="CharacterEllipsis" MaxWidth="190"/>
                  </Grid>
                  <WrapPanel x:Name="FontChips"/>
                  <Button x:Name="AddFontBtn" Style="{StaticResource Chip}" Content="+  Add a font file (.ttf / .otf)" HorizontalAlignment="Stretch" Margin="0,4,0,0"/>
                  <TextBlock x:Name="SetNote" Text="Right-click a font you added to remove it" Foreground="#5F5C69" FontSize="10.5" HorizontalAlignment="Center" Margin="0,7,0,0"/>
                  <!-- the rest of the settings are built in code, grouped into sections -->
                  <StackPanel x:Name="SetMore"/>
                </StackPanel>
              </ScrollViewer>
            </Grid>
          </Grid>
        </Grid>
      </Grid>
    </Border>

    <!-- accent colour picker -->
    <Popup x:Name="AccentPopup" PlacementTarget="{Binding ElementName=PaletteBtn}" Placement="Bottom" HorizontalOffset="-150" VerticalOffset="8"
           AllowsTransparency="True" StaysOpen="False" PopupAnimation="Fade">
      <Border Background="#F2141418" BorderBrush="#40FFFFFF" BorderThickness="1" CornerRadius="16" Padding="14,12" Width="214">
        <StackPanel>
          <TextBlock Text="Accent colour" Foreground="#F4F4F8" FontSize="13" FontWeight="Bold"/>
          <WrapPanel x:Name="AccentSwatches" Margin="0,10,0,0"/>
          <Button x:Name="AlbumAccentBtn" Style="{StaticResource Chip}" Content="Match album art" Margin="0,10,0,0" HorizontalAlignment="Stretch"/>
          <Button x:Name="CustomAccentBtn" Style="{StaticResource Chip}" Content="Custom colour..." Margin="0,6,0,0" HorizontalAlignment="Stretch"/>
        </StackPanel>
      </Border>
    </Popup>

    <!-- lyric that floats under the pill -->
    <Grid x:Name="FloatLyric" Width="320" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="16,92,0,0" IsHitTestVisible="False" Opacity="0">
      <Grid.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="1" Opacity="0.95" Color="#000000"/></Grid.Effect>
      <TextBlock x:Name="FloatA" Text="" Foreground="#F4F4F8" FontSize="15.5" FontWeight="Bold" TextAlignment="Center" TextWrapping="Wrap" VerticalAlignment="Top" Opacity="0">
        <TextBlock.RenderTransform><TranslateTransform x:Name="FloatAY"/></TextBlock.RenderTransform>
      </TextBlock>
      <TextBlock x:Name="FloatB" Text="" Foreground="#F4F4F8" FontSize="15.5" FontWeight="Bold" TextAlignment="Center" TextWrapping="Wrap" VerticalAlignment="Top" Opacity="0">
        <TextBlock.RenderTransform><TranslateTransform x:Name="FloatBY"/></TextBlock.RenderTransform>
      </TextBlock>
    </Grid>

    <!-- effects layer for the opening animation -->
    <Canvas x:Name="Fx" IsHitTestVisible="False"/>
    <!-- opening animation: just the logo -->
    <Grid x:Name="Splash" IsHitTestVisible="False">
      <Grid x:Name="SplashHolder" Width="170" Height="170" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="101,150,0,0"
            RenderTransformOrigin="0.5,0.5" Opacity="0">
        <Grid.RenderTransform>
          <TransformGroup>
            <ScaleTransform x:Name="SplashScale" ScaleX="0.55" ScaleY="0.55"/>
            <RotateTransform x:Name="SplashRot" Angle="-120"/>
            <TranslateTransform x:Name="SplashMove"/>
          </TransformGroup>
        </Grid.RenderTransform>
        <Image x:Name="SplashMark" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality">
          <Image.Effect><DropShadowEffect x:Name="SplashGlow" BlurRadius="34" ShadowDepth="0" Color="#FFFFFF" Opacity="0"/></Image.Effect>
        </Image>
        <Rectangle x:Name="SplashSheen" IsHitTestVisible="False">
          <Rectangle.Fill>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
              <LinearGradientBrush.RelativeTransform><TranslateTransform x:Name="SplashSheenX" X="-1.3" Y="-1.3"/></LinearGradientBrush.RelativeTransform>
              <GradientStop Color="#00FFFFFF" Offset="0.36"/>
              <GradientStop Color="#F2FFFFFF" Offset="0.5"/>
              <GradientStop Color="#00FFFFFF" Offset="0.64"/>
            </LinearGradientBrush>
          </Rectangle.Fill>
        </Rectangle>
      </Grid>
    </Grid>
  </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$UI = @{}
foreach ($n in 'MiniBtn','VideoTools','HideBrowserBtn','ArtShade','ArtButtons','PopOutBtn','VideoBtn','VideoLayer','VideoImg','VideoStatus','ProfileBtn','ProfileIcon','ProfileIconY','ProfileText','ProfileTextY','PaletteBtn','AccentPopup','AccentSwatches','AlbumAccentBtn','CustomAccentBtn','SeekBg','SeekThumbScale','VolBg','VolThumb','VolThumbScale','PreBg','PreThumbScale','Backdrop','Backdrop2','Shade','WinGrid','Shell','ShellClip','Tint','TintA','TintB','PillLayer','PillArtBox','PillArt','PillTitle','PillArtist','PillBars',
               'CardLayer','PlayerView','PlayerX','ArtBox','ArtBack','ArtFront','ArtBlur','ArtMark','Viz','SourceText','SourceBadge','SourceIcon','SourceSwitch','SourceRow','VideoBtnText','EqTargets','EqChanRow','LyricsBtn','EqBtn',
               'CardLyric','CardTitle','CardArtist','SeekTrack','SeekFill','SeekThumb','PosText','DurText',
               'PlayGlow','ShuffleBtn','SmartBadge','PrevBtn','PlayBtn','NextBtn','RepeatBtn','RepeatBadge','MuteIcon','VolTrack','VolFill','VolLabel',
               'WingHost','SetSearch','SetSearchHint','SetSearchClear','SetSearchBox','SetPage','SetNoMatch','SetTopHead','SetTopCardBox','SetTopCard','SetFontHead','AppEqView','AppEqX','AppEqBackBtn','AppEqMark','AppEqScroll','AppEqList','AppEqPill','AppEqPillText','AppEqPillY','AppEqPillMark','AppEqPillGlow','LogsBtn','LogsIcon','CommView','CommX','CommBackBtn','CommSub','CommScroll','CommList','VersionTag','CreditRow','CreditY','CreditName','UpdPill','UpdPillY','UpdMark','UpdMarkFill','UpdMarkRot','UpdMarkGlow','UpdPillText','UpdDot','UpdDotGlow','NewsView','NewsX','NewsBackBtn','NewsMark','NewsTitle','NewsList','VolTrack','InfoBtn','InfoView','InfoX','InfoBackBtn','InfoList','LyricSwatches','SetScroll','SetMore','SetBtn','SetView','SetX','SetBackBtn','SetPreview','FontChips','AddFontBtn','SetNote','EqExpandBtn','EqView','EqX','BackBtn','EqSwitch','EqKnob','EqDot','EqStatus','Graph','PreTrack','PreFill','PreThumb','PreText',
               'Chips','SaveRow','SaveName','SaveHint','FloatLyric','FloatA','FloatB','FloatAY','FloatBY','CardLyricY',

               'Fx','Splash','SplashHolder','SplashScale','SplashRot','SplashMove','SplashMark','SplashGlow','SplashSheen','SplashSheenX') {
    $UI[$n] = $window.FindName($n)
}

$bc = New-Object Windows.Media.BrushConverter
# a brush from "#RRGGBB" / "#AARRGGBB"; a missing or broken value gives soft grey (and a note in the log) instead of stopping the app
function Brush($hex) {
    try { return $bc.ConvertFromString([string]$hex) }
    catch {
        try { $cs0 = @(Get-PSCallStack); Write-Log 'colour' ('bad brush "' + [string]$hex + '" from ' + (($cs0 | Select-Object -Skip 1 -First 3 | ForEach-Object { [string]$_.Command + ':' + [string]$_.ScriptLineNumber }) -join ' < ')) } catch {}
        return (New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(200, 200, 210)))
    }
}
# a colour from "#RRGGBB" / "#AARRGGBB"; a missing or broken value gives a soft grey instead of stopping the app
function Col($hex) {
    try { return [Windows.Media.ColorConverter]::ConvertFromString([string]$hex) }
    catch { try { $cs1 = @(Get-PSCallStack); Write-Log 'colour' ('bad colour "' + [string]$hex + '" from ' + (($cs1 | Select-Object -Skip 1 -First 3 | ForEach-Object { [string]$_.Command + ':' + [string]$_.ScriptLineNumber }) -join ' < ')) } catch {}; return [Windows.Media.Color]::FromRgb(200, 200, 210) }
}
function Acc([string]$alpha = '') {
    $hex = $S.Accent
    if ($S.AccentMode -eq 'Album' -and $M -and $M.AlbumHex) { $hex = $M.AlbumHex }
    return '#' + $alpha + $hex.TrimStart('#')
}

function Load-Bitmap([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    $b = New-Object Windows.Media.Imaging.BitmapImage
    $b.BeginInit(); $b.CacheOption = 'OnLoad'; $b.UriSource = New-Object Uri($path); $b.EndInit(); $b.Freeze()
    return $b
}

function New-Ease([string]$mode) {
    if ($mode -eq 'InOut') { $e3 = New-Object Windows.Media.Animation.QuinticEase; $e3.EasingMode = 'EaseInOut' }
    elseif ($mode -eq 'Soft') { $e3 = New-Object Windows.Media.Animation.SineEase; $e3.EasingMode = 'EaseInOut' }
    elseif ($mode -eq 'Back') { $e3 = New-Object Windows.Media.Animation.BackEase; $e3.EasingMode = 'EaseOut'; $e3.Amplitude = 0.4 }
    elseif ($mode -eq 'In') { $e3 = New-Object Windows.Media.Animation.CubicEase; $e3.EasingMode = 'EaseIn' }
    else { $e3 = New-Object Windows.Media.Animation.QuinticEase; $e3.EasingMode = 'EaseOut' }
    return $e3
}

function Anim($target, $prop, [double]$to, [int]$ms = 260, [int]$delay = 0, [string]$ease = 'Out') {
    $a = New-Object Windows.Media.Animation.DoubleAnimation
    $a.To = $to
    if ($delay -gt 0) { $a.BeginTime = [TimeSpan]::FromMilliseconds($delay) }
    $a.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($ms))
    $a.EasingFunction = New-Ease $ease
    $target.BeginAnimation($prop, $a)
}

# one continuous keyframed animation per property: @(@(ms, value, 'Out'|'InOut'|'Soft'|'Linear'), ...)
function Keys($target, $prop, $frames, [switch]$Forever) {
    $k = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames
    foreach ($f in $frames) {
        $kf = New-Object Windows.Media.Animation.EasingDoubleKeyFrame
        $kf.Value = [double]$f[1]
        $kf.KeyTime = [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds([double]$f[0]))
        $mode = if (@($f).Count -gt 2) { [string]$f[2] } else { 'Out' }
        if ($mode -ne 'Linear') { $kf.EasingFunction = New-Ease $mode }
        [void]$k.KeyFrames.Add($kf)
    }
    if ($Forever) { $k.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever }
    $target.BeginAnimation($prop, $k)
}

$OP = [Windows.UIElement]::OpacityProperty
$TX = [Windows.Media.TranslateTransform]::XProperty
$TY = [Windows.Media.TranslateTransform]::YProperty

# ------------------------------------------------------------------ effects kit (opening, update and minimize animations)
# Everything here is drawn on a Canvas: shockwave rings, spark bursts, orbiting arcs, a logo that slams together
# from slices, a scan line. Each effect animates itself once and is cleared before the next sequence.
function Tween($target, $prop, [double]$from, [double]$to, [int]$ms, [int]$delay = 0, [string]$ease = 'Out', [switch]$Forever) {
    $tw = New-Object Windows.Media.Animation.DoubleAnimation
    $tw.From = $from; $tw.To = $to
    $tw.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds([Math]::Max(1, $ms)))
    if ($delay -gt 0) { $tw.BeginTime = [TimeSpan]::FromMilliseconds($delay) }
    if ($ease -ne 'Linear') { $tw.EasingFunction = New-Ease $ease }
    if ($Forever) { $tw.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever }
    $target.BeginAnimation($prop, $tw)
}
function Fx-Brush([string]$hex) { $fb = New-Object Windows.Media.SolidColorBrush (Col $hex); $fb.Freeze(); return $fb }
function Fx-Place($fxCanvas, $el, [double]$x, [double]$y) {
    [Windows.Controls.Canvas]::SetLeft($el, $x); [Windows.Controls.Canvas]::SetTop($el, $y)
    [void]$fxCanvas.Children.Add($el)
}
# an expanding (or, with toS < fromS, collapsing) ring
function Fx-Ring($fxCanvas, [double]$cx, [double]$cy, [double]$size, [string]$hex, [int]$delay, [int]$ms,
                 [double]$fromS, [double]$toS, [double]$peak = 0.85, [double]$thick = 2, [string]$ease = 'Out') {
    $ring = New-Object Windows.Shapes.Ellipse
    $ring.Width = $size; $ring.Height = $size; $ring.Stroke = Fx-Brush $hex; $ring.StrokeThickness = $thick
    $ring.Opacity = 0; $ring.IsHitTestVisible = $false
    $ring.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
    $rs = New-Object Windows.Media.ScaleTransform $fromS, $fromS; $ring.RenderTransform = $rs
    Fx-Place $fxCanvas $ring ($cx - $size / 2) ($cy - $size / 2)
    Tween $rs ([Windows.Media.ScaleTransform]::ScaleXProperty) $fromS $toS $ms $delay $ease
    Tween $rs ([Windows.Media.ScaleTransform]::ScaleYProperty) $fromS $toS $ms $delay $ease
    Keys $ring $OP @(@(0, 0), @([Math]::Max(1, $delay), 0, 'Linear'), @(($delay + $ms * 0.18), $peak, 'Soft'), @(($delay + $ms), 0, 'Soft'))
}
# sparks: thin glowing streaks that fly outward and shrink
function Fx-Burst($fxCanvas, [double]$cx, [double]$cy, [int]$count, [string[]]$hexes, [int]$delay, [double]$dist, [int]$ms = 700) {
    for ($si = 0; $si -lt $count; $si++) {
        $ang = (2 * [Math]::PI * $si / $count) + ((Get-Random -Minimum -100 -Maximum 100) / 100.0) * (0.5 * [Math]::PI / $count)
        $far = $dist * (0.55 + (Get-Random -Maximum 100) / 160.0)
        $len = 7 + (Get-Random -Maximum 10)
        $spark = New-Object Windows.Shapes.Rectangle
        $spark.Width = 2.2; $spark.Height = $len; $spark.RadiusX = 1.1; $spark.RadiusY = 1.1
        $spark.Fill = Fx-Brush $hexes[$si % $hexes.Count]; $spark.Opacity = 0; $spark.IsHitTestVisible = $false
        $spark.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
        $sg = New-Object Windows.Media.TransformGroup
        $ssc = New-Object Windows.Media.ScaleTransform 1, 1
        $srot = New-Object Windows.Media.RotateTransform ($ang * 180 / [Math]::PI + 90)
        $smv = New-Object Windows.Media.TranslateTransform 0, 0
        $sg.Children.Add($ssc); $sg.Children.Add($srot); $sg.Children.Add($smv); $spark.RenderTransform = $sg
        Fx-Place $fxCanvas $spark ($cx - 1.1) ($cy - $len / 2)
        $sd = $delay + (Get-Random -Maximum 70)
        $sms = [int]($ms * (0.75 + (Get-Random -Maximum 50) / 100.0))
        Tween $smv $TX ([Math]::Cos($ang) * 10) ([Math]::Cos($ang) * $far) $sms $sd 'Out'
        Tween $smv $TY ([Math]::Sin($ang) * 10) ([Math]::Sin($ang) * $far) $sms $sd 'Out'
        Tween $ssc ([Windows.Media.ScaleTransform]::ScaleYProperty) 1.6 0.15 $sms $sd 'Out'
        Keys $spark $OP @(@(0, 0), @([Math]::Max(1, $sd), 0, 'Linear'), @(($sd + 60), 1, 'Linear'), @(($sd + $sms), 0, 'Soft'))
    }
}
# a glowing arc sweeping around a centre; with -Forever it keeps orbiting
function Fx-Arc($fxCanvas, [double]$cx, [double]$cy, [double]$r, [string]$hex, [int]$delay, [int]$ms,
                [double]$sweep = 110, [double]$spin = 360, [double]$peak = 0.9, [double]$thick = 2, [switch]$Forever) {
    $a1 = $sweep * [Math]::PI / 180
    $fig = New-Object Windows.Media.PathFigure
    $fig.StartPoint = New-Object Windows.Point((2 * $r), $r)
    $seg = New-Object Windows.Media.ArcSegment((New-Object Windows.Point(($r + $r * [Math]::Cos($a1)), ($r + $r * [Math]::Sin($a1)))),
                                               (New-Object Windows.Size($r, $r)), 0, ($sweep -gt 180), 'Clockwise', $true)
    $fig.Segments.Add($seg)
    $geo = New-Object Windows.Media.PathGeometry; $geo.Figures.Add($fig)
    $arc = New-Object Windows.Shapes.Path
    $arc.Data = $geo; $arc.Width = 2 * $r; $arc.Height = 2 * $r; $arc.StrokeThickness = $thick
    $arc.StrokeStartLineCap = 'Round'; $arc.StrokeEndLineCap = 'Round'; $arc.IsHitTestVisible = $false; $arc.Opacity = 0
    $ag = New-Object Windows.Media.LinearGradientBrush
    $ag.StartPoint = New-Object Windows.Point(1, 0.5); $ag.EndPoint = New-Object Windows.Point(0.2, 1)
    $ag.GradientStops.Add((New-Object Windows.Media.GradientStop((Col $hex), 0)))
    $ag.GradientStops.Add((New-Object Windows.Media.GradientStop((Col ('#00' + $hex.TrimStart('#').Substring([Math]::Max(0, $hex.TrimStart('#').Length - 6)))), 1)))
    $arc.Stroke = $ag
    $arc.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
    $arot = New-Object Windows.Media.RotateTransform 0; $arc.RenderTransform = $arot
    Fx-Place $fxCanvas $arc ($cx - $r) ($cy - $r)
    $angP = [Windows.Media.RotateTransform]::AngleProperty
    if ($Forever) {
        Tween $arot $angP 0 $spin $ms $delay 'Linear' -Forever
        Tween $arc $OP 0 $peak 700 $delay 'Soft'
    } else {
        Tween $arot $angP 0 $spin $ms $delay 'Out'
        Keys $arc $OP @(@(0, 0), @([Math]::Max(1, $delay), 0, 'Linear'), @(($delay + $ms * 0.2), $peak, 'Soft'), @(($delay + $ms), 0, 'Soft'))
    }
}
# the logo arrives as horizontal slices that slam in from alternating sides and lock together
# a bright line that scans down over the logo while it assembles


$saveTimer = New-Object Windows.Threading.DispatcherTimer
$saveTimer.Interval = [TimeSpan]::FromMilliseconds(50)
$saveTimer.Add_Tick({ $saveTimer.Stop(); Apply-Eq })
$stateTimer = New-Object Windows.Threading.DispatcherTimer
$stateTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$stateTimer.Add_Tick({ $stateTimer.Stop(); Save-State })
# the sound follows you while you drag: the EQ is re-applied at most every 50 ms
# (the timer is no longer restarted on every mouse move), settings are written once you stop
function Queue-Save {
    if (-not $saveTimer.IsEnabled) { $saveTimer.Start() }
    $stateTimer.Stop(); $stateTimer.Start()
}

# artwork placeholder: the Unmusique logo
$markBmp = Load-Bitmap (Join-Path $AppDir 'mark.png')
$UI.ArtMark.Source = $markBmp
$UI.SplashMark.Source = $markBmp
if ($markBmp) {
    $mask = New-Object Windows.Media.ImageBrush($markBmp); $mask.Stretch = 'Uniform'
    $UI.SplashSheen.OpacityMask = $mask.psobject.BaseObject
    $UI.PillArt.ImageSource = $markBmp
}

# ------------------------------------------------------------------ pill <-> card
$PILL_W = 300; $PILL_H = 60; $CARD_W = 320
# the open card's height is yours to set: drag the handle on its edge (Settings > Window keeps it)
$CARD_H = [int][Math]::Max(420, [Math]::Min(1000, $(if ($S.CardH) { [double]$S.CardH } else { 468 })))
$WIN_H = $CARD_H + 152

$UI.CardLayer.Height = $CARD_H
$CardGrip = New-Object Windows.Controls.Border
$CardGrip.Width = 120; $CardGrip.Height = 14; $CardGrip.Background = Brush '#01000000'; $CardGrip.Cursor = [Windows.Input.Cursors]::SizeNS
$CardGrip.HorizontalAlignment = 'Center'; $CardGrip.VerticalAlignment = 'Bottom'; $CardGrip.Margin = New-Object Windows.Thickness(0, 0, 0, -2)
$CardGrip.ToolTip = 'Drag to make the widget taller or shorter'
$gbar = New-Object Windows.Controls.Border; $gbar.Width = 38; $gbar.Height = 4; $gbar.CornerRadius = New-Object Windows.CornerRadius(2); $gbar.Background = Brush '#40FFFFFF'; $gbar.VerticalAlignment = 'Center'
$CardGrip.Child = $gbar
[Windows.Controls.Panel]::SetZIndex($CardGrip, 50)
[void]$UI.CardLayer.Children.Add($CardGrip)
$GripDrag = @{ On = $false; Y = 0.0; H = 0.0 }
$CardGrip.Add_MouseEnter({ $gbar.Background = Brush '#99FFFFFF' })
$CardGrip.Add_MouseLeave({ if (-not $GripDrag.On) { $gbar.Background = Brush '#40FFFFFF' } })
$CardGrip.Add_MouseLeftButtonDown({ param($src, $e)
    $GripDrag.On = $true; $GripDrag.Y = [System.Windows.Forms.Cursor]::Position.Y; $GripDrag.H = [double]$CARD_H
    [void]$src.CaptureMouse(); $e.Handled = $true })
$CardGrip.Add_MouseMove({ param($src, $e)
    if (-not $GripDrag.On) { return }
    $dpi = [Windows.Media.VisualTreeHelper]::GetDpi($window).DpiScaleY
    $dy = ([System.Windows.Forms.Cursor]::Position.Y - $GripDrag.Y) / $dpi / [double]$S.Scale
    Set-CardH ($GripDrag.H + $(if ($ShellAnchor -eq 'up') { -$dy } else { $dy })) })
$CardGrip.Add_MouseLeftButtonUp({ param($src, $e) $GripDrag.On = $false; $src.ReleaseMouseCapture(); $gbar.Background = Brush '#40FFFFFF'; $e.Handled = $true })
function Place-Grip { $CardGrip.VerticalAlignment = $(if ($ShellAnchor -eq 'up') { 'Top' } else { 'Bottom' }); $CardGrip.Margin = $(if ($ShellAnchor -eq 'up') { New-Object Windows.Thickness(0, -2, 0, 0) } else { New-Object Windows.Thickness(0, 0, 0, -2) }) }
$UI.Shell.Add_SizeChanged({
    Update-ShellClip
})

# The pill opens into the card downward, or upward when it's near the bottom of the screen (Settings > Card opens).
# Opening upward = the card is anchored by its bottom edge; the window shifts so the pill itself never moves.
$ShellAnchor = 'down'
$SHELL_BOT = 130
function Pill-LocalTop { if ($ShellAnchor -eq 'up') { return ($WIN_H - $SHELL_BOT - 60) } return 22 }
function Set-ShellAnchor([string]$dir) {
    if ($dir -eq $ShellAnchor) { return }
    $k0 = [double]$S.Scale
    $oldTop = Pill-LocalTop
    $script:ShellAnchor = $dir
    if ($dir -eq 'up') { $UI.Shell.VerticalAlignment = 'Bottom'; $UI.Shell.Margin = New-Object Windows.Thickness(26, 0, 0, $SHELL_BOT) }
    else { $UI.Shell.VerticalAlignment = 'Top'; $UI.Shell.Margin = New-Object Windows.Thickness(26, 22, 0, 0) }
    $newTop = Pill-LocalTop
    try { Place-Grip } catch {}
    $UI.FloatLyric.Margin = New-Object Windows.Thickness(16, ($newTop + 70), 0, 0)
    $window.Top = $window.Top + ($oldTop - $newTop) * $k0
}
function Pick-ExpandDir {
    if ($S.OpenDir -eq 'down') { return 'down' }
    if ($S.OpenDir -eq 'up') { return 'up' }
    $k0 = [double]$S.Scale
    $pillY = $window.Top + (Pill-LocalTop) * $k0
    $wa0 = Get-AreaAt ($window.Left + 176 * $k0) ($pillY + 30 * $k0)
    $needDown = $pillY + ($CARD_H + 8) * $k0
    if ($needDown -le $wa0.Bottom) { return 'down' }
    if ($pillY + 60 * $k0 - ($CARD_H + 8) * $k0 -ge $wa0.Top) { return 'up' }
    return 'down'
}
# where the window's top would be with the card opening downward (what gets saved, so restarts don't jump)
# change the card's height (the pill never moves: opening upward, the card grows up)
function Set-CardH([double]$h) {
    $h = [Math]::Round([Math]::Max(420, [Math]::Min(1000, $h)))
    if ($h -eq $CARD_H) { return }
    $k0 = [double]$S.Scale
    $oldTop = Pill-LocalTop
    $script:CARD_H = [int]$h; $script:WIN_H = $CARD_H + 152; $S.CardH = $CARD_H
    $window.Height = $WIN_H * $k0
    $newTop = Pill-LocalTop
    if ($newTop -ne $oldTop) { $window.Top = $window.Top + ($oldTop - $newTop) * $k0 }
    $UI.CardLayer.Height = $CARD_H
    if ($S.Expanded) { $UI.Shell.BeginAnimation([Windows.FrameworkElement]::HeightProperty, $null); $UI.Shell.Height = $CARD_H }
    Queue-Save
}
function Get-NormTop { return ($window.Top + ((Pill-LocalTop) - 22) * [double]$S.Scale) }
function Expand {
    if ($S.Expanded) { return }
    try { Set-ShellAnchor (Pick-ExpandDir) } catch {}
    $S.Expanded = $true
    Keys $UI.Shell ([Windows.FrameworkElement]::WidthProperty) @(@(0, $UI.Shell.ActualWidth), @(460, $CARD_W, 'Out'))
    Keys $UI.Shell ([Windows.FrameworkElement]::HeightProperty) @(@(0, $UI.Shell.ActualHeight), @(520, $CARD_H, 'Out'))
    Anim $UI.PillLayer $OP 0 160
    Anim $UI.CardLayer $OP 1 380 120 'Soft'
    Anim $UI.FloatLyric $OP 0 160
    $UI.CardLayer.IsHitTestVisible = $true
    $UI.PillLayer.IsHitTestVisible = $false
    Refresh-Volume
}

function Collapse {
    if (-not $S.Expanded) { return }
    $S.Expanded = $false
    Keys $UI.Shell ([Windows.FrameworkElement]::WidthProperty) @(@(0, $UI.Shell.ActualWidth), @(440, $PILL_W, 'Out'))
    Keys $UI.Shell ([Windows.FrameworkElement]::HeightProperty) @(@(0, $UI.Shell.ActualHeight), @(420, $PILL_H, 'Out'))
    Anim $UI.CardLayer $OP 0 160
    Anim $UI.PillLayer $OP 1 320 160 'Soft'
    $UI.CardLayer.IsHitTestVisible = $false
    $UI.PillLayer.IsHitTestVisible = $true
    $UI.SaveRow.Visibility = 'Collapsed'
    if ($S.View -ne 'Player') { Show-View 'Player' -Instant }
    Update-FloatLyric -Force
}

$hoverTimer = New-Object Windows.Threading.DispatcherTimer
$hoverTimer.Interval = [TimeSpan]::FromMilliseconds(160)
$hoverTimer.Add_Tick({ $hoverTimer.Stop(); if ($UI.Shell.IsMouseOver) { Expand } })
$leaveTimer = New-Object Windows.Threading.DispatcherTimer
$leaveTimer.Interval = [TimeSpan]::FromMilliseconds(900)
$leaveTimer.Add_Tick({
    $leaveTimer.Stop()
    # only the main player screen folds by itself; every other page stays open until you go back or fold it yourself
    if ($S.View -ne 'Player') { return }
    if (-not $DialogOpen -and -not $BigEq -and -not $UI.Shell.IsMouseOver -and -not $UI.AccentPopup.IsOpen -and -not $UI.SaveName.IsKeyboardFocused -and $S.DragIdx -lt 0 -and -not $M.SeekDrag -and -not $M.VolDrag -and -not $M.PreDrag) {
        if ($S.FoldToLogo) { Minimize-ToLogo } else { Collapse }
    }
})
$UI.Shell.Add_MouseEnter({ $leaveTimer.Stop(); if (-not $S.Expanded -and $S.HoverOpen) { $hoverTimer.Start() } })
$UI.Shell.Add_MouseLeave({ $hoverTimer.Stop(); $leaveTimer.Start() })

# drag the widget anywhere by its background
$UI.Shell.Add_MouseLeftButtonDown({ param($src, $e)
    if ($e.Handled) { return }
    if ($Wv -and $Wv.AdOn -and $Wv.Ctl -and $Wv.Ctl.IsMouseOver) { return }
    if ($e.OriginalSource -is [Windows.Controls.Primitives.ButtonBase]) { return }
    $dl = $window.Left; $dt = $window.Top
    try { $window.DragMove() } catch {}
    # with "Open on hover" off, a click (not a drag) on the pill opens the card
    if (-not $S.HoverOpen -and -not $S.Expanded -and [Math]::Abs($window.Left - $dl) + [Math]::Abs($window.Top - $dt) -lt 3) { Expand }
    Queue-Save })

function Show-View([string]$name, [switch]$Instant) {
    $prevView = [string]$S.View
    $S.View = $name
    $ms = if ($Instant) { 1 } else { 320 }
    $views = @(@('Player', $UI.PlayerView, $UI.PlayerX), @('Eq', $UI.EqView, $UI.EqX), @('Settings', $UI.SetView, $UI.SetX), @('Info', $UI.InfoView, $UI.InfoX), @('News', $UI.NewsView, $UI.NewsX), @('Community', $UI.CommView, $UI.CommX), @('AppEq', $UI.AppEqView, $UI.AppEqX))
    foreach ($vw in $views) {
        if ($vw[0] -eq $name) {
            Anim $vw[1] $OP 1 $ms 60 'Soft'; Anim $vw[2] $TX 0 $ms 60; $vw[1].IsHitTestVisible = $true
        } else {
            Anim $vw[1] $OP 0 ([Math]::Min($ms, 180)); Anim $vw[2] $TX $(if ($vw[0] -eq 'Player') { -40 } else { 40 }) $ms; $vw[1].IsHitTestVisible = $false
        }
    }
    try { Update-AppEqPill } catch {}
    if ($name -eq 'Eq') { Build-Graph; Build-Chips; Update-Preamp; Update-EqSwitch }
    else { $UI.SaveRow.Visibility = 'Collapsed' }
    if ($name -eq 'Info') { Build-Info }
    if ($name -eq 'News') { Build-News }
    if ($name -eq 'Community') { Open-Community }
    if ($name -eq 'AppEq') { if ($prevView -ne 'AppEq') { $script:AppEqFrom = $prevView }; Build-AppEq; $UI.AppEqScroll.ScrollToTop() }
    if ($name -eq 'Settings') { Build-Fonts; Update-LyricsBtn; Update-SetSwitches; Build-LyricSwatches; $UI.SetScroll.ScrollToTop() }
}
$UI.EqBtn.Add_Click({ Show-View 'Eq' })
$UI.AppEqPill.Add_Click({ Show-View 'AppEq' })
$UI.BackBtn.Add_Click({ Show-View 'Player' })
$UI.SetBtn.Add_Click({ Show-View 'Settings' })
# ---- fonts: the default, a few good ones that come with Windows, and any .ttf / .otf you add
$DialogOpen = $false
$FontDir = Join-Path $DataDir 'fonts'
$FontGone = Join-Path $FontDir 'removed.txt'
# fonts you removed are deleted at the next start (Windows keeps a loaded font file locked until then)
try {
    if (Test-Path $FontGone) {
        foreach ($gf in @(Get-Content -Path $FontGone)) { if ($gf) { Remove-Item -LiteralPath (Join-Path $FontDir $gf) -Force -ErrorAction SilentlyContinue } }
        Remove-Item -LiteralPath $FontGone -Force -ErrorAction SilentlyContinue
    }
} catch {}
$SysFontPicks = @('Bahnschrift', 'Segoe UI', 'Georgia', 'Consolas', 'Trebuchet MS', 'Segoe Print', 'Cascadia Code', 'Palatino Linotype')
$SysFonts = @{}
try { foreach ($sf in [Windows.Media.Fonts]::SystemFontFamilies) { $SysFonts[[string]$sf.Source] = $true } } catch {}
function Get-UserFonts {
    $list = @()
    if (-not (Test-Path $FontDir)) { return $list }
    $gone = @(); if (Test-Path $FontGone) { $gone = @(Get-Content -Path $FontGone) }
    foreach ($ff in @(Get-ChildItem -LiteralPath $FontDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.ttf', '.otf' })) {
        if ($gone -contains $ff.Name) { continue }
        try {
            $gt = New-Object Windows.Media.GlyphTypeface (New-Object Uri $ff.FullName)
            $fam = [string]($gt.Win32FamilyNames.Values | Select-Object -First 1)
            if (-not $fam) { $fam = [string]($gt.FamilyNames.Values | Select-Object -First 1) }
            if ($fam) { $list += @{ Name = $fam; File = $ff.Name } }
        } catch {}
    }
    return $list
}
function Get-FontFor([string]$key) {
    try {
        if ($key -like 'sys:*') { return (New-Object Windows.Media.FontFamily ($key.Substring(4))) }
        if ($key -like 'file:*') { return (New-Object Windows.Media.FontFamily ((New-Object Uri ($FontDir.TrimEnd('\') + '\')), ('./#' + $key.Substring(5)))) }
    } catch {}
    return (New-Object Windows.Media.FontFamily 'Segoe UI Variable Display, Segoe UI')
}
function Apply-Font([string]$key) {
    $fam = Get-FontFor $key
    $S.Font = $key
    $window.FontFamily = $fam
    if ($BigEq) { $BigEq.FontFamily = $fam }
    if ($OrbUI) { foreach ($ot in $OrbUI.OrbLyA, $OrbUI.OrbLyB) { if ($ot) { $ot.FontFamily = $fam } } }
    $UI.SetPreview.FontFamily = $fam
    $UI.SetPreview.Text = $(if ($M -and $M.Title) { $M.Title } else { 'Unmusique' })
}
function Set-Note([string]$text) { $UI.SetNote.Text = $text; Keys $UI.SetNote $OP @(@(0, 0.2), @(260, 1, 'Soft')) }
function New-FontChip([string]$label, [string]$key, [bool]$mine) {
    $fc = New-Object Windows.Controls.Button
    $fc.Style = $window.FindResource('Chip')
    $fc.Content = $label; $fc.Tag = $key; $fc.FontFamily = Get-FontFor $key; $fc.FontSize = 12.5
    $fc.Margin = New-Object Windows.Thickness(0, 0, 6, 7)
    if ($S.Font -eq $key) { $fc.Background = $window.FindResource('Chrome'); $fc.Foreground = Brush '#0C0B10' }
    $fc.Add_Click({ param($src, $e) Apply-Font ([string]$src.Tag); Build-Fonts; Queue-Save })
    if ($mine) {
        $fc.ToolTip = 'Right-click to remove'
        $fc.Add_MouseRightButtonUp({ param($src, $e) Remove-UserFont ([string]$src.Tag); $e.Handled = $true })
    }
    [void]$UI.FontChips.Children.Add($fc)
}
function Build-Fonts {
    $UI.FontChips.Children.Clear()
    New-FontChip 'Default' 'default' $false
    foreach ($sp in $SysFontPicks) { if ($SysFonts.ContainsKey($sp)) { New-FontChip $sp ('sys:' + $sp) $false } }
    foreach ($uf in @(Get-UserFonts)) { New-FontChip $uf.Name ('file:' + $uf.Name) $true }
    $UI.SetPreview.FontFamily = Get-FontFor $S.Font
    $UI.SetPreview.Text = $(if ($M -and $M.Title) { $M.Title } else { 'Unmusique' })
}
function Remove-UserFont([string]$key) {
    $nm = $key.Substring(5)
    $hit = @(Get-UserFonts | Where-Object { $_.Name -eq $nm })
    if (-not $hit.Count) { return }
    if ($S.Font -eq $key) { Apply-Font 'default'; Queue-Save }
    foreach ($h in $hit) {
        $fp = Join-Path $FontDir $h.File
        try { Remove-Item -LiteralPath $fp -Force -ErrorAction Stop } catch { Add-Content -Path $FontGone -Value $h.File }
    }
    Build-Fonts; Set-Note ('Removed ' + $nm)
}
$UI.AddFontBtn.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Fonts (*.ttf, *.otf)|*.ttf;*.otf'; $dlg.Multiselect = $true; $dlg.Title = 'Add fonts to Unmusique'
    $script:DialogOpen = $true
    $picked = $dlg.ShowDialog($window)
    $script:DialogOpen = $false
    if (-not $picked) { return }
    if (-not (Test-Path $FontDir)) { New-Item -ItemType Directory -Path $FontDir -Force | Out-Null }
    $added = @(); $bad = 0
    foreach ($fp in $dlg.FileNames) {
        try {
            $gt = New-Object Windows.Media.GlyphTypeface (New-Object Uri $fp)
            $fam = [string]($gt.Win32FamilyNames.Values | Select-Object -First 1)
            if (-not $fam) { throw 'no name' }
            Copy-Item -LiteralPath $fp -Destination (Join-Path $FontDir ([IO.Path]::GetFileName($fp))) -Force
            $added += $fam
        } catch { $bad++ }
    }
    if ($added.Count) { Apply-Font ('file:' + $added[-1]); Queue-Save }
    Build-Fonts
    Set-Note $(if ($added.Count -and -not $bad) { 'Added ' + ($added -join ', ') } elseif ($added.Count) { 'Added ' + ($added -join ', ') + " (some files weren't fonts)" } else { "That file isn't a font Unmusique can use" })
})
try { if ($S.Font -and $S.Font -ne 'default') { Apply-Font $S.Font } } catch {}
$UI.SetBackBtn.Add_Click({ Show-View 'Player' })
$UI.InfoBtn.Add_Click({ Show-View 'Info' })
$UI.InfoBackBtn.Add_Click({ Show-View 'Player' })
# ---- keys & tips: every shortcut and mouse trick, grouped by where it works
$InfoGroups = @(
    @('KEYBOARD (WIDGET IN FOCUS)', @(
        @('Space', 'Play or pause'),
        @('Esc', 'Fold the card back into the pill'),
        @('Ctrl  +', 'Make the widget bigger'),
        @('Ctrl  -', 'Make the widget smaller'),
        @('Ctrl  0', 'Reset the widget size'))),
    @('WIDGET', @(
        @('Hover', 'Open the card (or click, if Open on hover is off)'),
        @('Drag', 'Move the widget by any empty spot'),
        @('Ctrl + scroll', 'Resize the widget (the full EQ follows)'),
        @('Double-click video', 'Jump to the browser that is playing it'))),
    @('EQUALIZER', @(
        @('Drag a point', 'Raise or lower that band'),
        @('Double-click', 'Reset a point to 0 dB'),
        @('Scroll a point', 'Fine steps of 0.5 dB'),
        @('Scroll elsewhere', 'Change the boost (full EQ)'),
        @('Right-click', 'Delete one of your presets (widget EQ chips)'),
        @('Enter', 'Save the preset you named'),
        @('Esc', 'Fold the full EQ back in'))),
    @('MINIMIZED LOGO', @(
        @('Click', 'Bring the widget back'),
        @('Drag', 'Move the logo'),
        @('Ctrl + scroll', 'Resize just the logo'))),
    @('VIDEO POP-OUT', @(
        @('Scroll', 'Resize the video player'),
        @('Drag', 'Move it'),
        @('Double-click', 'Jump to the browser'))),
    @('ELSEWHERE', @(
        @('Tray icon', 'Double-click to show or hide Unmusique'),
        @('Right-click font', 'Remove a font you added (Settings)')))
)
# the credit line: "Unmusique, made by xarp" - the name opens the maker's Discord profile
$MakerName = 'xarp'
$MakerUrl = 'https://discord.com/users/818140284470558731'
# opens a web page in the default browser (Start-Process alone silently does nothing on some PCs)
function Open-Url([string]$url) {
    try { $psi = New-Object Diagnostics.ProcessStartInfo $url; $psi.UseShellExecute = $true; [void][Diagnostics.Process]::Start($psi); return } catch {}
    try { Start-Process explorer.exe ('"' + $url + '"'); return } catch {}
    try { Start-Process 'rundll32.exe' ('url.dll,FileProtocolHandler ' + $url) } catch {}
}
function New-Credit {
    $cr0 = New-Object Windows.Controls.StackPanel
    $cr0.Orientation = 'Horizontal'; $cr0.HorizontalAlignment = 'Center'; $cr0.Margin = New-Object Windows.Thickness(0, 16, 0, 4)
    $lead = New-Object Windows.Controls.TextBlock
    $lead.Text = 'Unmusique v' + $AppVersion + ', made by '; $lead.Foreground = Brush '#5F5C69'; $lead.FontSize = 11
    $who = New-Object Windows.Controls.TextBlock
    $who.Text = $MakerName; $who.Foreground = Brush '#A9A6B4'; $who.FontSize = 11; $who.FontWeight = [Windows.FontWeights]::Bold
    $who.TextDecorations = [Windows.TextDecorations]::Underline; $who.Cursor = [Windows.Input.Cursors]::Hand
    $who.ToolTip = 'Open ' + $MakerName + ' on Discord'
    $who.Add_MouseEnter({ param($src, $e) $src.Foreground = Brush '#FFFFFF' })
    $who.Add_MouseLeave({ param($src, $e) $src.Foreground = Brush '#A9A6B4' })
    $who.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Open-Url $MakerUrl })
    [void]$cr0.Children.Add($lead); [void]$cr0.Children.Add($who)
    return $cr0
}
function Build-Info {
    $UI.InfoList.Children.Clear()
    $first = $true
    foreach ($grp in $InfoGroups) {
        $hd = New-Object Windows.Controls.TextBlock
        $hd.Text = [string]$grp[0]; $hd.Foreground = Brush '#77747F'; $hd.FontSize = 10.5; $hd.FontWeight = [Windows.FontWeights]::SemiBold
        $hd.Margin = New-Object Windows.Thickness(4, $(if ($first) { 2 } else { 18 }), 0, 8); $first = $false
        [void]$UI.InfoList.Children.Add($hd)
        $card = New-Object Windows.Controls.Border
        $card.CornerRadius = New-Object Windows.CornerRadius(14); $card.Background = Brush '#10FFFFFF'; $card.BorderBrush = Brush '#12FFFFFF'
        $card.BorderThickness = New-Object Windows.Thickness(1); $card.Padding = New-Object Windows.Thickness(12, 6, 12, 6)
        $inner = New-Object Windows.Controls.StackPanel; $card.Child = $inner
        foreach ($kv in $grp[1]) {
            $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 5, 0, 5)
            $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = New-Object Windows.GridLength(112)
            $c2 = New-Object Windows.Controls.ColumnDefinition; $c2.Width = New-Object Windows.GridLength(1, 'Star')
            $row.ColumnDefinitions.Add($c1); $row.ColumnDefinitions.Add($c2)
            # the key, as a little keycap
            $cap = New-Object Windows.Controls.Border
            $cap.CornerRadius = New-Object Windows.CornerRadius(7); $cap.Background = Brush '#1CFFFFFF'; $cap.BorderBrush = Brush '#2AFFFFFF'
            $cap.BorderThickness = New-Object Windows.Thickness(1, 1, 1, 2); $cap.Padding = New-Object Windows.Thickness(8, 2, 8, 2)
            $cap.HorizontalAlignment = 'Left'; $cap.VerticalAlignment = 'Center'
            $kt = New-Object Windows.Controls.TextBlock; $kt.Text = [string]$kv[0]; $kt.Foreground = Brush '#F4F4F8'; $kt.FontSize = 11; $kt.FontWeight = [Windows.FontWeights]::SemiBold
            $cap.Child = $kt
            [void]$row.Children.Add($cap)
            $dt = New-Object Windows.Controls.TextBlock; $dt.Text = [string]$kv[1]; $dt.Foreground = Brush '#C9C6D4'; $dt.FontSize = 11.5
            $dt.TextWrapping = 'Wrap'; $dt.VerticalAlignment = 'Center'; $dt.Margin = New-Object Windows.Thickness(8, 0, 0, 0)
            [Windows.Controls.Grid]::SetColumn($dt, 1); [void]$row.Children.Add($dt)
            [void]$inner.Children.Add($row)
        }
        [void]$UI.InfoList.Children.Add($card)
    }
    [void]$UI.InfoList.Children.Add((New-Credit))
}
function Set-Switch($sw, $knob, [bool]$on) {
    if ($on) { $sw.Background = $window.FindResource('Chrome'); $knob.Fill = Brush '#0C0B10' } else { $sw.Background = Brush '#2AFFFFFF'; $knob.Fill = Brush '#D9D7E2' }
    $knob.BeginAnimation([Windows.FrameworkElement]::MarginProperty, $null)
    $ma = New-Object Windows.Media.Animation.ThicknessAnimation
    $ma.To = New-Object Windows.Thickness($(if ($on) { 23 } else { 3 }), 0, 0, 0); $ma.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(200)); $ma.EasingFunction = New-Ease 'Out'
    $knob.BeginAnimation([Windows.FrameworkElement]::MarginProperty, $ma)
}
# the "album cover's colour" choice as a clear labelled pill (with the cover in it), instead of one more dot
function New-AlbumPick([bool]$on, $onClick) {
    $pk = New-Object Windows.Controls.Border; $pk.CornerRadius = New-Object Windows.CornerRadius(14); $pk.Height = 30; $pk.Padding = New-Object Windows.Thickness(4, 0, 12, 0)
    $pk.Margin = New-Object Windows.Thickness(0, 0, 8, 8); $pk.Cursor = [Windows.Input.Cursors]::Hand; $pk.BorderThickness = New-Object Windows.Thickness($(if ($on) { 2 } else { 1 }))
    $alb = Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))
    $pk.Background = New-Grad @(0, 0) @(1, 0) @(@((With-Alpha $alb $(if ($on) { 120 } else { 60 })), 0), @((With-Alpha $alb 20), 1))
    $pk.BorderBrush = Brush $(if ($on) { '#FFFFFF' } else { '#40FFFFFF' })
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'; $sp.VerticalAlignment = 'Center'
    $cov = New-Object Windows.Shapes.Ellipse; $cov.Width = 22; $cov.Height = 22; $cov.Margin = New-Object Windows.Thickness(0, 0, 8, 0)
    if ($UI.PillArt.ImageSource -and $UI.PillArt.ImageSource -ne $markBmp) { $ib = New-Object Windows.Media.ImageBrush $UI.PillArt.ImageSource; $ib.Stretch = 'UniformToFill'; $cov.Fill = $ib }
    else { $cov.Fill = New-Object Windows.Media.SolidColorBrush $alb }
    $cov.Stroke = Brush '#60FFFFFF'; $cov.StrokeThickness = 1
    $tx3 = New-Object Windows.Controls.TextBlock; $tx3.Text = 'Album cover colour'; $tx3.Foreground = Brush '#F4F4F8'; $tx3.FontSize = 12; $tx3.FontWeight = [Windows.FontWeights]::SemiBold; $tx3.VerticalAlignment = 'Center'
    [void]$sp.Children.Add($cov); [void]$sp.Children.Add($tx3)
    if ($on) { $ck = New-Object Windows.Controls.TextBlock; $ck.Text = [string][char]0xE73E; $ck.FontFamily = $window.FindResource('Icons'); $ck.FontSize = 10; $ck.Foreground = Brush '#FFFFFF'; $ck.VerticalAlignment = 'Center'; $ck.Margin = New-Object Windows.Thickness(8, 1, 0, 0); [void]$sp.Children.Add($ck) }
    $pk.Child = $sp
    $pk.ToolTip = 'Changes with every song to match its cover'
    $pk.Add_MouseLeftButtonDown($onClick)
    return $pk
}
function Build-LyricSwatches {
    $UI.LyricSwatches.Children.Clear()
    [void]$UI.LyricSwatches.Children.Add((New-AlbumPick ($S.LyricColor -eq 'album') { param($src, $e) $S.LyricColor = 'album'; Recolour-Lyrics; Build-LyricSwatches; Queue-Save; $e.Handled = $true }))
    $brk = New-Object Windows.Controls.Border; $brk.Width = 250; $brk.Height = 0; [void]$UI.LyricSwatches.Children.Add($brk)
    $opts = @(,@('white', 'White')) + @($AccentList | ForEach-Object { ,@($_, $_) })
    foreach ($op2 in $opts) {
        $key = [string]$op2[0]
        $sw = New-Object Windows.Shapes.Ellipse
        $sw.Width = 22; $sw.Height = 22; $sw.Margin = New-Object Windows.Thickness(0, 0, 7, 6)
        $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $key; $sw.ToolTip = [string]$op2[1]
        if ($key -eq 'white') { $sw.Fill = Brush '#F4F4F8' }
        elseif ($key -eq 'album') {
            # shows the actual cover, so it's clear this one follows the album
            if ($UI.PillArt.ImageSource -and $UI.PillArt.ImageSource -ne $markBmp) { $ib = New-Object Windows.Media.ImageBrush $UI.PillArt.ImageSource; $ib.Stretch = 'UniformToFill'; $sw.Fill = $ib }
            else { $sw.Fill = Brush (Lyric-Colour) }
        } else { $sw.Fill = Brush $key }
        $on = ($S.LyricColor -eq $key)
        $sw.Stroke = Brush $(if ($on) { '#FFFFFF' } else { '#30FFFFFF' }); $sw.StrokeThickness = $(if ($on) { 2.5 } else { 1 })
        $sw.Add_MouseLeftButtonDown({ param($src, $e) $S.LyricColor = [string]$src.Tag; Recolour-Lyrics; Build-LyricSwatches; Queue-Save; $e.Handled = $true })
        [void]$UI.LyricSwatches.Children.Add($sw)
    }
}
# ---- the settings sections. Every switch here changes something real in the app.
function Update-SetSwitches { Build-SetMore }
function Get-SetValue([string]$key) {
    if ($key -eq 'Startup') { return (Test-Startup) }
    return [bool]$S[$key]
}
function Set-SetValue([string]$key, [bool]$on) {
    if ($key -eq 'Startup') { Set-Startup $on; return }
    $S[$key] = $on
    Apply-Setting $key
    Queue-Save
}
# what each setting does
function Apply-Setting([string]$key) {
    switch ($key) {
        'Viz'       { $vis = $(if ($S.Viz) { 'Visible' } else { 'Hidden' }); $UI.Viz.Visibility = $vis; $UI.PillBars.Visibility = $vis }
        'ArtBg'     { $vis = $(if ($S.ArtBg) { 'Visible' } else { 'Collapsed' }); foreach ($el in $UI.Backdrop, $UI.Backdrop2, $UI.Tint, $UI.Shade) { $el.Visibility = $vis } }
        'OnTop'     { $window.Topmost = [bool]$S.OnTop; if ($OrbWin) { $OrbWin.Topmost = [bool]$S.OnTop } }
        'PillLyric' { Update-FloatLyric -Force }
        'OrbLyric'  { Update-OrbLyric $true }
        'LogoGrad'  { Refresh-Logo -NoRebuild }
        'LogoShadow' { Refresh-Logo -NoRebuild }
        'BtnShadow' { Apply-ButtonStyle }
        'ShowBpm'   { if ($OrbUI) { $OrbUI.OrbBpm.Visibility = $(if ($S.ShowBpm) { 'Visible' } else { 'Collapsed' }) } }
        'Fold'      { $leaveTimer.Interval = [TimeSpan]::FromMilliseconds([int]$S.FoldMs) }
    }
}
function Apply-AllSettings { foreach ($k in 'Viz', 'ArtBg', 'OnTop', 'ShowBpm', 'Fold') { try { Apply-Setting $k } catch {} }; try { Apply-BgStyle } catch {}; try { Apply-ButtonStyle } catch {}; try { Resize-Lyrics } catch {} }
function Set-Startup([bool]$on) {
    if (-not $on) { Remove-ItemProperty -Path $RunKey -Name 'Unmusique' -ErrorAction SilentlyContinue }
    else {
        $cmd = if (Test-Path $ExePath) { '"' + $ExePath + '"' } else { '"' + (Join-Path $env:WINDIR 'System32\wscript.exe') + '" "' + (Join-Path $AppDir 'Unmusique.vbs') + '"' }
        New-ItemProperty -Path $RunKey -Name 'Unmusique' -Value $cmd -PropertyType String -Force | Out-Null
    }
    Update-TrayItems
}
# ---- logo look: live preview, colour swatches, and applying changes
function Refresh-Logo([switch]$NoRebuild) {
    try { Set-OrbColour } catch {}
    try { Update-LogoPreview } catch {}
    Queue-Save
    if (-not $NoRebuild) { Build-SetMore }
}
$LogoPrev = @{}
function Add-LogoPreview($panel) {
    # a little stage showing the logo exactly as it'll look, over a light half and a dark half (like a desktop)
    $stage = New-Object Windows.Controls.Grid; $stage.Height = 96; $stage.Margin = New-Object Windows.Thickness(0, 10, 0, 8)
    $bg = New-Object Windows.Controls.Border; $bg.CornerRadius = New-Object Windows.CornerRadius(12)
    $bg.Background = New-Grad @(0, 0) @(1, 0) @(@((Col '#E9E4DC'), 0), @((Col '#E9E4DC'), 0.5), @((Col '#1E1D24'), 0.5), @((Col '#1E1D24'), 1))
    [void]$stage.Children.Add($bg)
    foreach ($half in 'Left', 'Right') {
        $stg = New-Object Windows.Controls.Grid; $stg.Width = 74; $stg.Height = 74; $stg.HorizontalAlignment = $half
        $stg.Margin = New-Object Windows.Thickness($(if ($half -eq 'Left') { 44 } else { 0 }), 0, $(if ($half -eq 'Right') { 44 } else { 0 }), 0)
        $mkR = { $r9 = New-Object Windows.Shapes.Rectangle; $r9.IsHitTestVisible = $false; $r9 }
        $ed = & $mkR
        $rg = New-Object Windows.Controls.Grid; $rg.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $rg.RenderTransform = New-Object Windows.Media.RotateTransform 0
        $rb = & $mkR; $rl = & $mkR; [void]$rg.Children.Add($rb); [void]$rg.Children.Add($rl)
        $sh = & $mkR; $sh.Fill = Brush '#000000'; $sh.Opacity = 0.45
        $shb = New-Object Windows.Media.Effects.BlurEffect; $shb.Radius = 5; $sh.Effect = $shb
        $sh.RenderTransform = New-Object Windows.Media.TranslateTransform 0, 1.5
        $lg = & $mkR
        $lge = New-Object Windows.Media.Effects.DropShadowEffect; $lge.ShadowDepth = 0; $lg.Effect = $lge
        $ln = & $mkR
        $sn = & $mkR; $sn.Fill = $OrbUI.OrbSheen.Fill
        foreach ($r0 in $ed, $rg, $sh, $lg, $ln, $sn) { [void]$stg.Children.Add($r0) }
        [void]$stage.Children.Add($stg)
        if ($RingSpin -and $RingSpin.Clock) { try { $rg.RenderTransform.ApplyAnimationClock([Windows.Media.RotateTransform]::AngleProperty, $RingSpin.Clock) } catch {} }
        $LogoPrev[$half] = @{ Host = $stg; Shadow = $sh; Logo = $lg; Glow = $lge; Sheen = $sn; Line = $ln; Edge = $ed; Ring = $rg; RingBody = $rb; RingLine = $rl; Ghosts = @($sh, $sn) }
    }
    [void]$panel.Children.Add($stage)
    Update-LogoPreview
}
function Update-LogoPreview {
    if (-not $LogoPrev.Count) { return }
    $lk = Get-LogoLook
    foreach ($pv in $LogoPrev.Values) {
        Set-DesignLayers $pv 0.8
        $pv.Line.Fill = $lk.Line; $pv.Edge.Fill = $lk.Edge; $pv.RingBody.Fill = $lk.RingBody; $pv.RingLine.Fill = $lk.RingLine
        $pv.Logo.Fill = $lk.Fill
        $pv.Glow.Color = $lk.Colour; $pv.Glow.BlurRadius = $lk.GlowR * 0.8; $pv.Glow.Opacity = $lk.GlowBase
        $pv.Sheen.Opacity = $lk.Sheen
        $pv.Shadow.Visibility = $(if ($lk.Shadow) { 'Visible' } else { 'Collapsed' })
        $pv.Host.Opacity = $lk.Opacity
    }
}
function Add-LogoColours($panel) {
    Add-SetDivider $panel
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(0, 10, 0, 8)
    $lb = New-SetLabel 'Colour' 'The design''s own colours, the album''s colour (changes with each song), your accent colour, or any colour'; $lb.Margin = New-Object Windows.Thickness(0)
    [void]$sp.Children.Add($lb)
    $wp = New-Object Windows.Controls.WrapPanel; $wp.Margin = New-Object Windows.Thickness(0, 9, 0, 0)
    $opts = @()
    $dzc = Get-Design; if ($dzc.Own) { $opts += ,@('design', ('The colours ' + $dzc.Label + ' was drawn in')) }
    $opts += @(,@('accent', 'Your accent colour')) + @(('#FFFFFF', '#FF3B6B', '#FF9F43', '#FFE14D', '#5BE37D', '#2EE6D6', '#4DA3FF', '#8F6BFF', '#E36BFF') | ForEach-Object { ,@($_, $_) })
    [void]$wp.Children.Add((New-AlbumPick ([string]$S.LogoColor -eq 'album') { param($src, $e) $S.LogoColor = 'album'; $S.LogoColorBy[[string]$S.LogoDesign] = 'album'; Refresh-Logo; $e.Handled = $true }))
    $brk = New-Object Windows.Controls.Border; $brk.Width = 250; $brk.Height = 0; [void]$wp.Children.Add($brk)
    foreach ($op4 in $opts) {
        $key = [string]$op4[0]
        $sw = New-Object Windows.Shapes.Ellipse
        $sw.Width = 22; $sw.Height = 22; $sw.Margin = New-Object Windows.Thickness(0, 0, 7, 6)
        $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $key; $sw.ToolTip = [string]$op4[1]
        if ($key -eq 'album') {
            if ($UI.PillArt.ImageSource -and $UI.PillArt.ImageSource -ne $markBmp) { $ib = New-Object Windows.Media.ImageBrush $UI.PillArt.ImageSource; $ib.Stretch = 'UniformToFill'; $sw.Fill = $ib }
            else { $sw.Fill = Brush ((Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))).ToString()) }
        } elseif ($key -eq 'accent') { $sw.Fill = Brush (Acc) }
        elseif ($key -eq 'design') { $sw.Fill = New-Grad @(0, 0) @(1, 1) @(@((Col $dzc.Own.C), 0.45), @((Col $(if ($dzc.Own.Line) { $dzc.Own.Line } else { $dzc.Own.Ring })), 0.55)) }
        else { $sw.Fill = Brush $key }
        $on = ([string]$S.LogoColor -eq $key)
        $sw.Stroke = Brush $(if ($on) { '#FFFFFF' } else { '#30FFFFFF' }); $sw.StrokeThickness = $(if ($on) { 2.5 } else { 1 })
        $sw.Add_MouseLeftButtonDown({ param($src, $e) $S.LogoColor = [string]$src.Tag; $S.LogoColorBy[[string]$S.LogoDesign] = [string]$src.Tag; Refresh-Logo; $e.Handled = $true })
        [void]$wp.Children.Add($sw)
    }
    [void]$sp.Children.Add($wp)
    [void]$panel.Children.Add($sp)
}
# settings groups: a big title the jump chips scroll to (hidden while searching, like the other extras)
$SetCats = @{}
function New-SetCategory([string]$key, [string]$title, [string]$sub) {
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(2, 30, 0, 0); $sp.Tag = 'cathead'
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $title; $t.Foreground = Brush '#F4F4F8'; $t.FontSize = 17; $t.FontWeight = [Windows.FontWeights]::Bold
    $u = New-Object Windows.Controls.TextBlock; $u.Text = $sub; $u.Foreground = Brush '#8D8A98'; $u.FontSize = 11; $u.TextWrapping = 'Wrap'; $u.Margin = New-Object Windows.Thickness(0, 2, 0, 0)
    $ln = New-Object Windows.Controls.Border; $ln.Height = 2; $ln.Width = 34; $ln.HorizontalAlignment = 'Left'; $ln.CornerRadius = New-Object Windows.CornerRadius(1); $ln.Background = Brush (Acc); $ln.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
    [void]$sp.Children.Add($t); [void]$sp.Children.Add($u); [void]$sp.Children.Add($ln)
    [void]$UI.SetMore.Children.Add($sp)
    $SetCats[$key] = $sp
}
function Add-SetJumpBar {
    $wp = New-Object Windows.Controls.WrapPanel; $wp.Margin = New-Object Windows.Thickness(0, 14, 0, 0); $wp.Tag = 'catbar'
    foreach ($c in @(@('you', 'You'), @('look', 'Look'), @('sound', 'Sound'), @('app', 'Widget & app'))) {
        $b = New-Object Windows.Controls.Border; $b.CornerRadius = New-Object Windows.CornerRadius(12); $b.Padding = New-Object Windows.Thickness(12, 5, 12, 5); $b.Margin = New-Object Windows.Thickness(0, 0, 6, 6)
        $b.Background = Brush '#14FFFFFF'; $b.BorderBrush = Brush '#22FFFFFF'; $b.BorderThickness = New-Object Windows.Thickness(1); $b.Cursor = [Windows.Input.Cursors]::Hand; $b.Tag = $c[0]
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $c[1]; $t.Foreground = Brush '#E6E4EE'; $t.FontSize = 11.5; $t.FontWeight = [Windows.FontWeights]::SemiBold; $b.Child = $t
        $b.Add_MouseEnter({ param($src, $e) $src.Background = Brush '#26FFFFFF' })
        $b.Add_MouseLeave({ param($src, $e) $src.Background = Brush '#14FFFFFF' })
        $b.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; $el = $SetCats[[string]$src.Tag]; if ($el) { try { $el.BringIntoView((New-Object Windows.Rect(0, 0, 10, 400))) } catch { $el.BringIntoView() } } })
        [void]$wp.Children.Add($b)
    }
    [void]$UI.SetMore.Children.Add($wp)
}
function New-SetSection([string]$title) {
    $hd = New-Object Windows.Controls.TextBlock
    $hd.Text = $title; $hd.Foreground = Brush '#8D8A98'; $hd.FontSize = 10.5; $hd.FontWeight = [Windows.FontWeights]::SemiBold
    $hd.Margin = New-Object Windows.Thickness(4, 16, 0, 7); $hd.Tag = 'sechead'
    [void]$UI.SetMore.Children.Add($hd)
    $card = New-Object Windows.Controls.Border; $card.Tag = 'seccard'
    $card.CornerRadius = New-Object Windows.CornerRadius(14); $card.Background = Brush '#10FFFFFF'; $card.BorderBrush = Brush '#12FFFFFF'
    $card.BorderThickness = New-Object Windows.Thickness(1); $card.Padding = New-Object Windows.Thickness(14, 4, 14, 4)
    $inner = New-Object Windows.Controls.StackPanel; $card.Child = $inner
    [void]$UI.SetMore.Children.Add($card)
    return $inner
}
function Add-SetDivider($panel) {
    if ($panel.Children.Count -gt 0) { $dv = New-Object Windows.Controls.Border; $dv.Height = 1; $dv.Background = Brush '#10FFFFFF'; [void]$panel.Children.Add($dv) }
}
function New-SetLabel([string]$title, [string]$desc) {
    $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'; $sp.Margin = New-Object Windows.Thickness(0, 0, 54, 0)
    $t1 = New-Object Windows.Controls.TextBlock; $t1.Text = $title; $t1.Foreground = Brush '#ECECF2'; $t1.FontSize = 13; $t1.FontWeight = [Windows.FontWeights]::SemiBold
    $t2 = New-Object Windows.Controls.TextBlock; $t2.Text = $desc; $t2.Foreground = Brush '#77747F'; $t2.FontSize = 11; $t2.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
    return $sp
}
function Add-SetToggle($panel, [string]$key, [string]$title, [string]$desc) {
    Add-SetDivider $panel
    $row = New-Object Windows.Controls.Grid; $row.MinHeight = 46; $row.Margin = New-Object Windows.Thickness(0, 4, 0, 4)
    [void]$row.Children.Add((New-SetLabel $title $desc))
    $sw = New-Object Windows.Controls.Border
    $sw.Width = 44; $sw.Height = 24; $sw.CornerRadius = New-Object Windows.CornerRadius(12); $sw.HorizontalAlignment = 'Right'; $sw.VerticalAlignment = 'Center'
    $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $key
    $kn = New-Object Windows.Shapes.Ellipse; $kn.Width = 18; $kn.Height = 18; $kn.HorizontalAlignment = 'Left'
    $on = Get-SetValue $key
    $kn.Margin = New-Object Windows.Thickness($(if ($on) { 23 } else { 3 }), 0, 0, 0)
    $sw.Child = $kn
    Set-Switch $sw $kn $on
    $sw.Add_MouseLeftButtonDown({ param($src, $e)
        $k2 = [string]$src.Tag; $nv = -not (Get-SetValue $k2)
        Set-SetValue $k2 $nv; Set-Switch $src $src.Child $nv; $e.Handled = $true })
    [void]$row.Children.Add($sw)
    [void]$panel.Children.Add($row)
}
function Add-SetChoice($panel, [string]$key, [string]$title, [string]$desc, $opts, [string]$current) {
    Add-SetDivider $panel
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(0, 10, 0, 8)
    $lb = New-SetLabel $title $desc; $lb.Margin = New-Object Windows.Thickness(0)
    [void]$sp.Children.Add($lb)
    $wp = New-Object Windows.Controls.WrapPanel; $wp.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
    foreach ($op3 in $opts) {
        $ch = New-Object Windows.Controls.Button
        $ch.Style = $window.FindResource('Chip'); $ch.Content = [string]$op3[1]; $ch.Tag = $key + '|' + [string]$op3[0]
        $ch.Margin = New-Object Windows.Thickness(0, 0, 6, 6)
        if ([string]$op3[0] -eq $current) { $ch.Background = $window.FindResource('Chrome'); $ch.Foreground = Brush '#0C0B10' }
        $ch.Add_Click({ param($src, $e)
            $wrap = $src.Parent
            if ($wrap -is [Windows.Controls.Panel]) {
                foreach ($sib in $wrap.Children) {
                    if (-not ($sib -is [Windows.Controls.Button])) { continue }
                    if ($sib -eq $src) { $sib.Background = $window.FindResource('Chrome'); $sib.Foreground = (Brush '#0C0B10') }
                    else { $sib.ClearValue([Windows.Controls.Control]::BackgroundProperty); $sib.ClearValue([Windows.Controls.Control]::ForegroundProperty) }
                }
            }
            $parts = ([string]$src.Tag).Split('|'); Set-SetChoice $parts[0] $parts[1] })
        [void]$wp.Children.Add($ch)
    }
    [void]$sp.Children.Add($wp)
    [void]$panel.Children.Add($sp)
}
function Set-SetChoice([string]$key, [string]$val) {
    $script:SetReflow = $true   # most settings rebuild the page to refresh other controls; pure look chips skip it (no lag)
    switch ($key) {
        'Size' { Set-WinScale ([double]::Parse($val, $inv)) }
        'Fold' { $S.FoldMs = [int]$val; Apply-Setting 'Fold'; Queue-Save }
        'LyricSize' { $S.LyricSize = [double]::Parse($val, $inv); Resize-Lyrics; Queue-Save }
        'WelcomeLayout' { $S.WelcomeLayout = $val; Queue-Save }
        'WelcomeBg' { $S.WelcomeBg = $val; Queue-Save }
        'WelcomeSecs' { $S.WelcomeSecs = [double]::Parse($val, $inv); Queue-Save }
        'LyricOpacity' { $S.LyricOpacity = [double]::Parse($val, $inv); $Ly.Shown = ''; Recolour-Lyrics; try { Update-FloatLyric -Force } catch {}; Queue-Save }
        'LyricShift' { $S.LyricShift = [double]::Parse($val, $inv); $Ly.Current = -2; Queue-Save }
        'LogoSize' { Set-LogoScale ([double]::Parse($val, $inv)) }
        'LogoStyle' { $S.LogoStyle = $val; Refresh-Logo }
        'LogoDesign' {
            $S.LogoDesign = $val
            # designs with their own artwork colours start in them; you can still pick any colour after
            # each style remembers the colour you picked for it; a style you haven't coloured yet keeps your current colour
            if ($S.LogoColorBy.ContainsKey($val)) { $S.LogoColor = [string]$S.LogoColorBy[$val] }
            elseif ($val -in 'sisterhood', 'sisterbrow') { $S.LogoColor = 'design' }   # 40's drawing starts in its own red pencil on paper
            if ([string]$S.LogoColor -eq 'design' -and -not $Designs[$val].Own) { $S.LogoColor = 'album' }
            try { Set-DesignLayers $OrbLayers 1.0 } catch {}
            Refresh-Logo -NoRebuild
        }
        'LogoOpacity' { $S.LogoOpacity = [double]::Parse($val, $inv); Refresh-Logo }
        'LogoGlow' { $S.LogoGlow = $val; Refresh-Logo }
        'PulseMode' { $S.PulseMode = $val; Queue-Save }
        'BtnStyle' { $S.BtnStyle = $val; Apply-ButtonStyle; Queue-Save }
        'BgStyle' { $S.BgStyle = $val; Apply-BgStyle; try { Apply-ButtonStyle } catch {}; Queue-Save; $script:SetReflow = $false }
        'BgOpacity' { $S.BgOpacity = [double]::Parse($val, $inv); try { $UI.Shell.Opacity = [double]$S.BgOpacity } catch {}; Queue-Save; $script:SetReflow = $false }
        'BgColor' {
            if ($val -eq 'custom') { Pick-CustomBg }
            else {
                $S.BgColor = $val
                if ([string]$S.BgStyle -notin 'glass', 'color') { $S.BgStyle = 'color'; Apply-BgStyle }   # a colour pick switches a plain look over to Solid; rebuild so the look chip updates too
                else { Apply-BgStyle; $script:SetReflow = $false }
                try { Apply-ButtonStyle } catch {}
                Queue-Save
            }
        }
        'BtnStrength' { $S.BtnStrength = $val; Apply-ButtonStyle; Queue-Save }
        'OpenDir' { $S.OpenDir = $val; Queue-Save }
        'EqSide' { $S.EqSide = $val; Queue-Save }
        'LogoLyricSide' { $S.LogoLyricSide = $val; if ($MiniOn) { Update-OrbSide }; Queue-Save }
    }
    if ($script:SetReflow) { Build-SetMore }
}
function Add-SetButtons($panel, $btns) {
    Add-SetDivider $panel
    $wp = New-Object Windows.Controls.WrapPanel; $wp.Margin = New-Object Windows.Thickness(0, 10, 0, 6)
    foreach ($bt in $btns) {
        $ch = New-Object Windows.Controls.Button
        $ch.Style = $window.FindResource('Chip'); $ch.Content = [string]$bt[1]; $ch.Tag = [string]$bt[0]
        $ch.Margin = New-Object Windows.Thickness(0, 0, 6, 6)
        $ch.Add_Click({ param($src, $e) Do-SetAction ([string]$src.Tag) })
        [void]$wp.Children.Add($ch)
    }
    [void]$panel.Children.Add($wp)
}
# ---- Settings > Buttons: make the buttons easy to see on any album cover
# Style: Soft (see-through, the original), Dark, Light, Outline or the album's colour; how strong; and a shadow.
$BtnNames = @('EqBtn', 'SetBtn', 'MiniBtn', 'HideBrowserBtn', 'PopOutBtn', 'ShuffleBtn', 'RepeatBtn', 'InfoBtn', 'BackBtn', 'EqExpandBtn',
              'NewsBackBtn', 'InfoBackBtn', 'AppEqBackBtn', 'CommBackBtn', 'SetBackBtn', 'LyricsBtn', 'PaletteBtn')
function Get-BtnLook {
    $k = $(switch ([string]$S.BtnStrength) { 'subtle' { 0.65 } 'strong' { 1.5 } default { 1.0 } })
    $lk = @{ Ring = '#00000000'; Shadow = [bool]$S.BtnShadow }
    switch ([string]$S.BtnStyle) {
        'dark'    { $lk.Bg = [Windows.Media.Color]::FromArgb([byte][Math]::Min(245, 150 * $k), 12, 11, 15); $lk.Fg = '#F4F4F8'; $lk.On = '#F4F4F8' }
        'light'   { $lk.Bg = [Windows.Media.Color]::FromArgb([byte][Math]::Min(250, 205 * $k), 244, 243, 248); $lk.Fg = '#17161C'; $lk.On = '#17161C' }
        'outline' { $lk.Bg = [Windows.Media.Color]::FromArgb([byte][Math]::Min(230, 105 * $k), 12, 11, 15); $lk.Fg = '#F4F4F8'; $lk.Ring = '#D9FFFFFF'; $lk.On = '#F4F4F8' }
        'accent'  {
            $ac = Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))
            $lk.Bg = [Windows.Media.Color]::FromArgb([byte][Math]::Min(250, 185 * $k), $ac.R, $ac.G, $ac.B)
            $lum = 0.299 * $ac.R + 0.587 * $ac.G + 0.114 * $ac.B
            $lk.Fg = $(if ($lum -gt 150) { '#141318' } else { '#FFFFFF' }); $lk.On = $lk.Fg
        }
        default   { $lk.Bg = [Windows.Media.Color]::FromArgb([byte][Math]::Min(200, 31 * $k * $k), 255, 255, 255); $lk.Fg = '#ECECF2'; $lk.On = '#ECECF2' }
    }
    if ([string]$S.BgStyle -eq 'glass') {
        # on the glass look the buttons go glass too: a thin translucent frost with a faint light rim, so the tint behind shows through them
        $ga = [byte][Math]::Min(125, 44 * $k)
        $lk.Bg = [Windows.Media.Color]::FromArgb($ga, 255, 255, 255); $lk.Ring = '#45FFFFFF'; $lk.Fg = '#F6F6FB'; $lk.On = '#F6F6FB'
    }
    return $lk
}
$BtnLook = $null
function New-BtnShadow { $fx = New-Object Windows.Media.Effects.DropShadowEffect; $fx.ShadowDepth = 1; $fx.BlurRadius = 10; $fx.Opacity = 0.65; $fx.Color = [Windows.Media.Colors]::Black; return $fx }
function Apply-ButtonStyle {
    $lk = Get-BtnLook; $script:BtnLook = $lk
    $bg = New-Object Windows.Media.SolidColorBrush $lk.Bg; $fg = Brush $lk.Fg; $ring = Brush $lk.Ring
    foreach ($bn in $BtnNames) {
        $b = $UI[$bn]; if (-not $b) { continue }
        $b.Background = $bg; $b.Foreground = $fg; $b.BorderBrush = $ring
        $b.Effect = $(if ($lk.Shadow) { New-BtnShadow } else { $null })
    }
    foreach ($pb in $UI.PrevBtn, $UI.NextBtn) { $pb.Foreground = Brush $(if ([string]$S.BtnStyle -eq 'light') { '#F4F4F8' } else { '#ECECF2' }); $pb.Effect = $(if ($lk.Shadow) { New-BtnShadow } else { $null }) }
    # the "what's playing" badge and the Watch button on the art follow it too
    foreach ($bb in $UI.SourceBadge, $UI.VideoBtn) {
        if (-not $bb) { continue }
        $bb.Background = $(if ([string]$S.BtnStyle -eq 'soft') { Brush '#8C0B0B0E' } else { $bg })
        $bb.BorderBrush = $ring; $bb.BorderThickness = New-Object Windows.Thickness($(if ([string]$S.BtnStyle -eq 'outline') { 1.5 } else { 0 }))
        $bb.Effect = $(if ($lk.Shadow) { New-BtnShadow } else { $null })
    }
    $sfg = $(if ([string]$S.BtnStyle -eq 'soft') { '#F4F4F8' } else { $lk.Fg })
    $UI.SourceText.Foreground = Brush $sfg; $UI.SourceIcon.Foreground = Brush $sfg; $UI.VideoBtn.Foreground = Brush $sfg
    try { Update-ModeButtons } catch {}
    try { Update-BtnPreview } catch {}
}
$BtnPrev = @{}
function Add-BtnPreview($panel) {
    # three sample buttons on a bright cover and three on a dark one, so you can see they stand out on both
    $stage = New-Object Windows.Controls.Grid; $stage.Height = 92; $stage.Margin = New-Object Windows.Thickness(0, 10, 0, 6)
    foreach ($cw in 1, 1) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = New-Object Windows.GridLength(1, 'Star'); $stage.ColumnDefinitions.Add($cd) }
    $BtnPrev.Clear(); $BtnPrev.Btns = @()
    $halves = @(@(0, '#F3EEE6', '#C7D3E4', 'Bright cover', '#5C5966', (New-Object Windows.CornerRadius(12, 0, 0, 12))), @(1, '#2B2934', '#111016', 'Dark cover', '#8D8A98', (New-Object Windows.CornerRadius(0, 12, 12, 0))))
    foreach ($hf in $halves) {
        $bd = New-Object Windows.Controls.Border; $bd.CornerRadius = $hf[5]
        $bd.Background = New-Grad @(0, 0) @(1, 1) @(@((Col $hf[1]), 0), @((Col $hf[2]), 1))
        [Windows.Controls.Grid]::SetColumn($bd, $hf[0])
        $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'
        $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.HorizontalAlignment = 'Center'
        foreach ($ic in 0xE9E9, 0xE713, 0xE921) {
            $b = New-Object Windows.Controls.Button; $b.Style = $window.FindResource('Round'); $b.Width = 30; $b.Height = 30; $b.Content = [string][char]$ic
            $b.Margin = New-Object Windows.Thickness(5, 0, 5, 0); $b.IsHitTestVisible = $false
            [void]$row.Children.Add($b); $BtnPrev.Btns += $b
        }
        [void]$sp.Children.Add($row)
        $cap = New-Object Windows.Controls.TextBlock; $cap.Text = $hf[3]; $cap.FontSize = 10; $cap.FontWeight = [Windows.FontWeights]::SemiBold; $cap.Foreground = Brush $hf[4]
        $cap.HorizontalAlignment = 'Center'; $cap.Margin = New-Object Windows.Thickness(0, 9, 0, 0); [void]$sp.Children.Add($cap)
        $bd.Child = $sp
        [void]$stage.Children.Add($bd)
    }
    [void]$panel.Children.Add($stage)
    Update-BtnPreview
}
function Update-BtnPreview {
    if (-not $BtnPrev.Btns) { return }
    $lk = Get-BtnLook
    foreach ($b in $BtnPrev.Btns) {
        $b.Background = New-Object Windows.Media.SolidColorBrush $lk.Bg; $b.Foreground = Brush $lk.Fg; $b.BorderBrush = Brush $lk.Ring
        $b.Effect = $(if ($lk.Shadow) { New-BtnShadow } else { $null })
    }
}
# ---- Settings search: by name, description, options, and by what people tend to call things
$SetSynonyms = @{
    'transparen' = 'opacity'; 'see-through' = 'opacity'; 'fade' = 'opacity'; 'color' = 'colour'; 'theme' = 'accent colour'
    'volume' = 'channels'; 'eq' = 'channels'; 'equalizer' = 'channels'; 'discord' = 'channels'; 'mic' = 'channels'; 'microphone' = 'channels'; 'game' = 'channels'; 'audio' = 'channels'
    'startup' = 'start with windows'; 'boot' = 'start with windows'; 'autostart' = 'start with windows'; 'minimi' = 'minimized logo'; 'icon' = 'minimized logo'
    'bpm' = 'pulse'; 'beat' = 'pulse'; 'karaoke' = 'lyrics'; 'words' = 'lyrics'; 'text size' = 'size'; 'bigger' = 'size'; 'smaller' = 'size'; 'scale' = 'size'
    'avatar' = 'profile'; 'picture' = 'profile'; 'username' = 'profile'; 'name' = 'profile'; 'intro' = 'welcome'; 'animation' = 'welcome'; 'greeting' = 'welcome'
    'backup' = 'settings folder'; 'reset' = 'reset settings'; 'ads' = 'skip ads'; 'youtube' = 'video'; 'font' = 'font'; 'update' = 'updates'
}
function Get-UiText($el) {
    if ($null -eq $el) { return '' }
    $sb = New-Object Text.StringBuilder
    if ($el -is [Windows.Controls.TextBlock]) { [void]$sb.Append(' ' + $el.Text) }
    if ($el -is [Windows.Controls.ContentControl] -and $el.Content -is [string]) { [void]$sb.Append(' ' + $el.Content) }
    if ($el -is [Windows.FrameworkElement] -and $el.ToolTip -is [string]) { [void]$sb.Append(' ' + $el.ToolTip) }
    if ($el -is [Windows.Controls.Panel]) { foreach ($ch in $el.Children) { [void]$sb.Append(' ' + (Get-UiText $ch)) } }
    elseif ($el -is [Windows.Controls.Border]) { [void]$sb.Append(' ' + (Get-UiText $el.Child)) }
    elseif ($el -is [Windows.Controls.ContentControl] -and $el.Content -is [Windows.UIElement]) { [void]$sb.Append(' ' + (Get-UiText $el.Content)) }
    return $sb.ToString()
}
function Test-SetMatch([string]$hay, [string[]]$words) {
    $h = $hay.ToLowerInvariant()
    foreach ($w in $words) {
        if ($h.Contains($w)) { continue }
        $alt = ''; foreach ($k in $SetSynonyms.Keys) { if ($w.StartsWith($k) -or $k.StartsWith($w)) { $alt = $SetSynonyms[$k]; break } }
        if ($alt -and $h.Contains($alt)) { continue }
        return $false
    }
    return $true
}
function Is-Divider($el) { return ($el -is [Windows.Controls.Border] -and $el.Height -eq 1 -and -not $el.Child) }
function Filter-Settings([string]$q) {
    $q = $q.Trim().ToLowerInvariant()
    $UI.SetSearchHint.Visibility = $(if ($q) { 'Collapsed' } else { 'Visible' })
    $UI.SetSearchClear.Visibility = $(if ($q) { 'Visible' } else { 'Collapsed' })
    $words = @($q -split '\s+' | Where-Object { $_ })
    $any = $false
    # the built-in lyrics & colours card and the fonts
    $topHit = $false
    foreach ($row in $UI.SetTopCard.Children) {
        if (Is-Divider $row) { $row.Visibility = $(if ($q) { 'Collapsed' } else { 'Visible' }); continue }
        $hit = (-not $q) -or (Test-SetMatch ('lyrics colours ' + (Get-UiText $row)) $words)
        $row.Visibility = $(if ($hit) { 'Visible' } else { 'Collapsed' }); if ($hit) { $topHit = $true }
    }
    foreach ($el in $UI.SetTopHead, $UI.SetTopCardBox) { $el.Visibility = $(if ($topHit) { 'Visible' } else { 'Collapsed' }) }
    $fontHit = (-not $q) -or (Test-SetMatch ('font text typeface ' + (Get-UiText $UI.FontChips)) $words)
    foreach ($el in $UI.SetFontHead, $UI.FontChips, $UI.AddFontBtn, $UI.SetNote) { $el.Visibility = $(if ($fontHit) { 'Visible' } else { 'Collapsed' }) }
    if ($topHit -or $fontHit) { $any = $true }
    # the sections built in code: a header, then its card of rows
    $kids = @($UI.SetMore.Children); $head = $null
    for ($i = 0; $i -lt $kids.Count; $i++) {
        $el = $kids[$i]
        if ($el.Tag -eq 'sechead') { $head = $el; continue }
        if ($el.Tag -eq 'keep') { continue }   # lyrics & colours, fonts: handled above
        if ($el.Tag -ne 'seccard') { $el.Visibility = $(if ($q) { 'Collapsed' } else { 'Visible' }); continue }
        $title = $(if ($head) { Get-UiText $head } else { '' })
        $whole = $q -and (Test-SetMatch $title $words)
        $inner = $el.Child; $secHit = $false
        foreach ($row in @($inner.Children)) {
            if (Is-Divider $row) { $row.Visibility = $(if ($q) { 'Collapsed' } else { 'Visible' }); continue }
            $hit = (-not $q) -or $whole -or (Test-SetMatch ($title + ' ' + (Get-UiText $row)) $words)
            $row.Visibility = $(if ($hit) { 'Visible' } else { 'Collapsed' }); if ($hit) { $secHit = $true }
        }
        $el.Visibility = $(if ($secHit) { 'Visible' } else { 'Collapsed' }); if ($head) { $head.Visibility = $el.Visibility }
        if ($secHit) { $any = $true }
        $head = $null
    }
    $UI.SetNoMatch.Visibility = $(if ($q -and -not $any) { 'Visible' } else { 'Collapsed' })
}
$setSearchT = New-Object Windows.Threading.DispatcherTimer
$setSearchT.Interval = [TimeSpan]::FromMilliseconds(140)
$setSearchT.Add_Tick({ $setSearchT.Stop(); try { Filter-Settings ([string]$UI.SetSearch.Text); $UI.SetScroll.ScrollToTop() } catch {} })
$UI.SetSearch.Add_TextChanged({ $UI.SetSearchHint.Visibility = $(if ($UI.SetSearch.Text) { 'Collapsed' } else { 'Visible' }); $setSearchT.Stop(); $setSearchT.Start() })
$UI.SetSearch.Add_GotKeyboardFocus({ $UI.SetSearchBox.BorderBrush = Brush (Acc 'AA') })
$UI.SetSearch.Add_LostKeyboardFocus({ $UI.SetSearchBox.BorderBrush = Brush '#16FFFFFF' })
$UI.SetSearch.Add_PreviewKeyDown({ param($src, $e) if ($e.Key -eq 'Escape' -and $UI.SetSearch.Text) { $UI.SetSearch.Text = ''; $e.Handled = $true } })
$UI.SetSearchClear.Add_Click({ $UI.SetSearch.Text = ''; [void]$UI.SetSearch.Focus() })
$SetResetArm = [DateTime]::MinValue
function Do-SetAction([string]$act) {
    switch ($act) {
        'check'  { Start-UpdateCheck; Set-Note 'Checking for updates... an update prompt appears if there is one' }
        'folder' { try { Start-Process explorer.exe $DataDir } catch {} }
        'welcomepreview' { try { Show-Welcome -Preview } catch { Write-Log 'welcome' $_.Exception.Message } }
        'reset'  {
            if (([DateTime]::Now - $SetResetArm).TotalSeconds -gt 4) { $script:SetResetArm = [DateTime]::Now; Set-Note 'Press Reset again to put every setting on this page back to default'; return }
            $script:SetResetArm = [DateTime]::MinValue
            foreach ($sk in $SetBools) { $S[$sk] = $true }
            $S.TimeLeft = $false; $S.BeatFx = $false; $S.ShowBpm = $false; $S.FoldMs = 900; $S.LyricSize = 1.0; $S.LyricShift = 0.0; Resize-Lyrics; Set-LogoScale 1.0; $S.OpenDir = 'auto'; $S.EqSide = 'auto'; $S.LogoLyricSide = 'auto'
            $S.LogoStyle = 'solid'; $S.LogoColor = 'album'; $S.LogoColorBy = @{}; $S.LogoGrad = $false; $S.LogoOpacity = 1.0; $S.LogoGlow = 'soft'; $S.LogoShadow = $true; $S.PulseMode = 'tempo'; $S.LogoDesign = 'unmusique'; $S.BtnStyle = 'soft'; $S.BtnStrength = 'normal'; $S.BtnShadow = $false; Apply-ButtonStyle; try { Set-DesignLayers $OrbLayers 1.0 } catch {}; Set-OrbColour
            $S.LyricColor = 'white'; $S.Lyrics = $true; Update-LyricsBtn; Recolour-Lyrics
            Apply-Font 'default'; Set-WinScale 1.0
            Apply-AllSettings; Update-FloatLyric -Force; Queue-Save
            Show-View 'Settings'; Set-Note 'Settings reset (your EQ and presets were kept)'
        }
    }
}
$SetBuildSec = 0.3
function Build-SetMore {
    # the page takes a moment to build and the lyrics can't move during it, so a line that's due in that moment shows first
    try {
        $was0 = $Ly.Current
        Tick-Lyrics ([Math]::Min(0.8, $SetBuildSec))
        if ($Ly.Current -ne $was0 -and -not $Ly.InPump) {
            $Ly.InPump = $true
            $Ly.EarlyUntil = [DateTime]::Now.AddSeconds([Math]::Min(0.8, $SetBuildSec) + 0.2)
            # let the new line reach the screen before the page build holds the window up
            $fr = New-Object Windows.Threading.DispatcherFrame
            [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{ $fr.Continue = $false })
            try { [Windows.Threading.Dispatcher]::PushFrame($fr) } finally { $Ly.InPump = $false }
        }
    } catch {}
    $sw0 = [Diagnostics.Stopwatch]::StartNew()
    Build-SetMoreNow
    $script:SetBuildSec = $sw0.Elapsed.TotalSeconds
    try { Tick-Lyrics } catch {}
}
function Build-SetMoreNow {
    $UI.SetMore.Children.Clear()
    $LogoPrev.Clear(); $SetCats.Clear()
    # four groups, each with its sections. The chips at the top jump to a group; the search box finds any single setting.
    Add-SetJumpBar
    New-SetCategory 'you' 'You' 'Your profile and the hello you get at start'
    try { Add-ProfileEntry } catch { Write-Log 'settings' ('profile: ' + $_.Exception.Message) }
    try { Add-WelcomeSettings } catch { Write-Log 'settings' ('welcome: ' + $_.Exception.Message) }
    New-SetCategory 'look' 'Look' 'How the widget, its buttons, lyrics and the minimized logo look'
    foreach ($el in @($UI.SetTopHead, $UI.SetTopCardBox, $UI.SetFontHead, $UI.FontChips, $UI.AddFontBtn, $UI.SetNote)) {
        try { $par = $el.Parent; if ($par -and $par -ne $UI.SetMore) { [void]$par.Children.Remove($el) }; if ($el.Tag -ne 'keep') { $el.Tag = 'keep' }; [void]$UI.SetMore.Children.Add($el) } catch {}
    }
    $UI.SetTopHead.Margin = New-Object Windows.Thickness(4, 16, 0, 7)
    $sec = New-SetSection 'LOOK'
    $sizes = @(@('0.85', 'Small'), @('1', 'Normal'), @('1.15', 'Large'), @('1.3', 'Extra large'))
    $near = ($sizes | Sort-Object { [Math]::Abs([double]::Parse($_[0], $inv) - [double]$S.Scale) } | Select-Object -First 1)[0]
    Add-SetChoice $sec 'Size' 'Widget size' 'Ctrl + scroll on the widget fine-tunes it' $sizes $near
    Add-SetToggle $sec 'Viz' 'Visualizer' 'Bars that move with the music on the art and the pill'
    Add-SetChoice $sec 'BgStyle' 'Widget look' 'What fills the widget behind everything' @(@('album', 'Album art'), @('dark', 'Dark glass'), @('glass', 'Frosted glass'), @('color', 'Solid colour')) ([string]$S.BgStyle)
    Add-SetChoice $sec 'BgColor' 'Widget colour' 'Your own colour for the Frosted glass and Solid looks (instead of the album''s)' @(@('#2A2E3A', 'Slate'), @('#33304A', 'Indigo'), @('#1E3A38', 'Teal'), @('#3A2A3C', 'Plum'), @('#3A3026', 'Warm'), @('#24262B', 'Graphite'), @('custom', 'Custom...')) ([string]$S.BgColor)
    Add-SetChoice $sec 'BgOpacity' 'Widget opacity' 'How see-through the whole widget is over your desktop' @(@('1', '100%'), @('0.9', '90%'), @('0.8', '80%'), @('0.65', '65%'), @('0.5', '50%')) ($(@('1', '0.9', '0.8', '0.65', '0.5') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.BgOpacity) } | Select-Object -First 1))
    $sec = New-SetSection 'BUTTONS'
    Add-BtnPreview $sec
    Add-SetChoice $sec 'BtnStyle' 'Style' 'If buttons are hard to see on some covers, Dark, Light or Outline make them stand out' @(@('soft', 'Soft'), @('dark', 'Dark'), @('light', 'Light'), @('outline', 'Outline'), @('accent', 'Album colour')) ([string]$S.BtnStyle)
    Add-SetChoice $sec 'BtnStrength' 'Strength' 'How solid the button backgrounds are' @(@('subtle', 'Subtle'), @('normal', 'Normal'), @('strong', 'Strong')) ([string]$S.BtnStrength)
    Add-SetToggle $sec 'BtnShadow' 'Shadow' 'A soft shadow under each button, so they lift off bright covers'
    $sec = New-SetSection 'LYRICS'
    Add-SetChoice $sec 'LyricSize' 'Lyric size' 'How big the lyric lines are, everywhere they show' @(@('0.85', 'Small'), @('1', 'Normal'), @('1.2', 'Large'), @('1.4', 'Huge')) ($(@('0.85', '1', '1.2', '1.4') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.LyricSize) } | Select-Object -First 1))
    Add-SetChoice $sec 'LyricOpacity' 'Lyric opacity' 'How see-through the lyric lines are, everywhere they show' @(@('1', '100%'), @('0.85', '85%'), @('0.7', '70%'), @('0.5', '50%'), @('0.35', '35%')) ($(@('1', '0.85', '0.7', '0.5', '0.35') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.LyricOpacity) } | Select-Object -First 1))
    Add-SetToggle $sec 'PillLyric' 'Lyrics under the pill' 'The current line floats under the small widget'
    Add-SetToggle $sec 'OrbLyric' 'Lyrics next to the logo' 'Show the current line beside the minimized logo'
    Add-SetChoice $sec 'LogoLyricSide' 'Lyrics beside the logo' 'Where the lyric sits around the minimized logo. Auto keeps it away from the edge of the screen' @(@('auto', 'Auto'), @('left', 'Left'), @('right', 'Right'), @('above', 'Above'), @('below', 'Below')) ([string]$S.LogoLyricSide)
    $sec = New-SetSection 'MINIMIZED LOGO'
    Add-LogoPreview $sec
    Add-SetChoice $sec 'LogoDesign' 'Style' 'Which logo: the Unmusique symbol, Mi amor''s heartbeat, the Fete de la vanille sticker, Ciao''s snake that turns while music plays, or Sisterhood, the spiral eye drawn by 40 (with or without its eyebrow)' @(@('unmusique', 'Unmusique'), @('amor', 'Mi amor'), @('vanille', $Designs['vanille'].Label), @('ciao', 'Ciao'), @('sisterhood', 'Sisterhood'), @('sisterbrow', 'Sisterhood (brow)')) ([string]$S.LogoDesign)
    Add-SetChoice $sec 'LogoStyle' 'Finish' 'Solid, see-through glass, glowing neon, or just a hint of it' @(@('solid', 'Solid'), @('glass', 'Glass'), @('neon', 'Neon'), @('clear', 'Transparent')) ([string]$S.LogoStyle)
    Add-LogoColours $sec
    Add-SetToggle $sec 'LogoGrad' 'Two-tone' 'Blend your colour into a second, neighbouring shade'
    Add-SetChoice $sec 'LogoOpacity' 'Logo opacity' 'How solid the logo itself looks over your desktop (lyrics have their own, under Lyrics)' @(@('1', '100%'), @('0.85', '85%'), @('0.7', '70%'), @('0.5', '50%')) ($(@('1', '0.85', '0.7', '0.5') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.LogoOpacity) } | Select-Object -First 1))
    Add-SetChoice $sec 'LogoGlow' 'Glow' 'The light around the logo (it breathes with the music)' @(@('off', 'Off'), @('soft', 'Soft'), @('strong', 'Strong')) ([string]$S.LogoGlow)
    Add-SetToggle $sec 'LogoShadow' 'Shadow' 'A soft shadow so it stands out on light backgrounds'
    Add-SetChoice $sec 'LogoSize' 'Logo size' 'Its own size, separate from the widget (Ctrl + scroll on the logo fine-tunes it)' @(@('0.75', 'Small'), @('1', 'Normal'), @('1.35', 'Large'), @('1.7', 'Huge')) ($(@('0.75', '1', '1.35', '1.7') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.LogoScale) } | Select-Object -First 1))
    Add-SetToggle $sec 'BeatSway' 'Move with the music' 'The logo pulses along with what''s playing'
    Add-SetChoice $sec 'PulseMode' 'Pulse with' 'Tempo: a steady beat at the song''s BPM.  Music: swells and settles with the sound itself' @(@('tempo', 'Tempo (BPM)'), @('music', 'Music (the sound)')) ([string]$S.PulseMode)
    Add-SetToggle $sec 'BeatFx' 'Strong beat effects' 'Punch, twist, colour split and flash on each beat'
    Add-SetToggle $sec 'ShowBpm' 'BPM counter' 'Show the song''s tempo under the logo'
    New-SetCategory 'sound' 'Sound & playback' 'Channels, and what plays and how'
    try { Add-PerAppEntry } catch { Write-Log 'eq' ('per-app settings: ' + $_.Exception.Message) }
    $sec = New-SetSection 'PLAYBACK & VIDEO'
    Add-SetToggle $sec 'TimeLeft' 'Show time left' 'Count down the end time (-1:23) instead of the length'
    Add-SetToggle $sec 'MusicFirst' 'Music apps first' 'Show Spotify and other players before browser videos'
    Add-SetToggle $sec 'SkipAds' 'Skip ads automatically' 'Press Skip on YouTube ads as soon as it''s allowed'
    New-SetCategory 'app' 'Widget & app' 'Where it opens, how it behaves, updates and your data'
    $sec = New-SetSection 'WINDOW'
    Add-SetToggle $sec 'HoverOpen' 'Open on hover' 'Off: click the pill to open the card instead'
    Add-SetToggle $sec 'FoldToLogo' 'Fold to logo' 'When your cursor leaves, go straight to the minimized logo instead of the pill'
    Add-SetChoice $sec 'Fold' 'Fold back' 'How long the card stays open after the mouse leaves' @(@('450', 'Quickly'), @('900', 'Normal'), @('2000', 'Slowly')) ([string]$S.FoldMs)
    Add-SetToggle $sec 'OnTop' 'Always on top' 'Keep Unmusique above other windows'
    Add-SetToggle $sec 'HideFullscreen' 'Hide in fullscreen' 'Tuck the widget away while a game or video is running fullscreen, and bring it back after'
    Add-SetToggle $sec 'Startup' 'Start with Windows' 'Open Unmusique when you sign in'
    Add-SetChoice $sec 'OpenDir' 'Card opens' 'Auto opens upward when the widget is near the bottom of the screen' @(@('auto', 'Auto'), @('down', 'Down'), @('up', 'Up')) ([string]$S.OpenDir)
    Add-SetChoice $sec 'EqSide' 'Full EQ opens' 'Auto opens toward the side with more room' @(@('auto', 'Auto'), @('left', 'Left'), @('right', 'Right')) ([string]$S.EqSide)
    $sec = New-SetSection 'UPDATES & YOUR DATA'
    Add-SetToggle $sec 'AutoUpdate' 'Check for updates' 'Look for a new version at start and every few hours'
    Add-SetButtons $sec @(@('check', 'Check now'), @('folder', 'Open settings folder'), @('reset', 'Reset settings'))
    [void]$UI.SetMore.Children.Add((New-Credit))
    try { Filter-Settings ([string]$UI.SetSearch.Text) } catch {}
}

# ------------------------------------------------------------------ now playing (Windows media controls)
$M = @{ Mgr = $null; Sess = $null; Key = ''; Title = ''; Artist = ''; App = ''; Proc = ''; Source = ''
        PosBase = 0.0; PosAt = [DateTime]::Now; RawPos = -1.0; RawAt = [DateTime]::MinValue; RawPlaying = $false; Dur = 0.0; Playing = $false; Shuffle = $false; Repeat = 0
        SeekDrag = $false; PinApp = ''; SessCount = 0; SeekPreview = -1.0; SeekSentAt = [DateTime]::MinValue; VolDrag = $false; PreDrag = $false; AppVol = $false; Vol = 0.5; ShuffleMode = ''
        CanShuffle = $false; CanRepeat = $false; ModeHold = [DateTime]::MinValue; ArtTries = 0 }

$WinRtAsTask = $null
try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $WinRtAsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } |
        Select-Object -First 1
    $null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
    $null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime]
    $null = [Windows.Media.MediaPlaybackAutoRepeatMode, Windows.Media, ContentType = WindowsRuntime]
    $null = [Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType = WindowsRuntime]
    $null = [Windows.Storage.Streams.IInputStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
    $null = [Windows.Storage.Streams.IRandomAccessStreamReference, Windows.Storage.Streams, ContentType = WindowsRuntime]
} catch { $WinRtAsTask = $null }

function Wait-WinRT($asyncOp, [type]$type, [int]$ms = 1500) {
    $task = $WinRtAsTask.MakeGenericMethod($type).Invoke($null, @($asyncOp))
    if (-not $task.Wait($ms)) { return $null }
    return $task.Result
}

function App-Info([string]$aumid) {
    $id = $aumid
    if ($id -match '!') { $id = $id.Split('!')[-1] }
    $id = [IO.Path]::GetFileNameWithoutExtension($id)
    $low = $aumid.ToLowerInvariant()
    # the player's real name, so the widget says iTunes, VLC, Deezer... rather than an app id
    $known = @(
        @('spotify', 'Spotify', 'Spotify'), @('itunes', 'iTunes', 'iTunes'), @('applemusic|apple music|appleinc\.apple', 'Apple Music', 'AppleMusic'),
        @('amazon.*music|amazonmusic', 'Amazon Music', 'Amazon Music'), @('deezer', 'Deezer', 'Deezer'), @('tidal', 'TIDAL', 'TIDAL'),
        @('soundcloud', 'SoundCloud', 'SoundCloud'), @('youtube.?music|ytmdesktop|th-ch', 'YouTube Music', 'YouTube Music'), @('pandora', 'Pandora', 'Pandora'),
        @('qobuz', 'Qobuz', 'Qobuz'), @('plexamp', 'Plexamp', 'Plexamp'), @('foobar', 'foobar2000', 'foobar2000'), @('musicbee', 'MusicBee', 'MusicBee'),
        @('aimp', 'AIMP', 'AIMP'), @('videolan|vlc', 'VLC', 'vlc'), @('winamp', 'Winamp', 'winamp'), @('mediamonkey', 'MediaMonkey', 'MediaMonkey'),
        @('audacious', 'Audacious', 'audacious'), @('cider', 'Cider', 'Cider'), @('tauon', 'Tauon', 'tauon'), @('discord', 'Discord', 'Discord'),
        @('chrome', 'Chrome', 'chrome'), @('msedge|microsoftedge|edge', 'Edge', 'msedge'), @('firefox', 'Firefox', 'firefox'), @('opera', 'Opera', 'opera'),
        @('brave', 'Brave', 'brave'), @('vivaldi', 'Vivaldi', 'vivaldi'), @('zunemusic|zunevideo|media\.player', 'Media Player', 'Microsoft.Media.Player'))
    foreach ($kn in $known) { if ($low -match $kn[0]) { return @{ Name = $kn[1]; Proc = $kn[2] } } }
    if ($low -match 'media') { return @{ Name = 'Media Player'; Proc = 'Microsoft.Media.Player' } }
    $nice = ($id -replace '^[A-Za-z0-9]+\.', '' -replace '_[a-z0-9]{10,}$', '')
    if (-not $nice) { $nice = $id }
    return @{ Name = $nice; Proc = $id }
}
# for a browser: which music site is it? (read from the browser windows' titles)
$SiteNames = @(@('SoundCloud', 'SoundCloud'), @('YouTube Music', 'YouTube Music'), @('YouTube', 'YouTube'), @('Spotify', 'Spotify'), @('Apple Music', 'Apple Music'),
    @('Deezer', 'Deezer'), @('TIDAL', 'TIDAL'), @('Bandcamp', 'Bandcamp'), @('Audiomack', 'Audiomack'), @('Amazon Music', 'Amazon Music'), @('Pandora', 'Pandora'),
    @('Twitch', 'Twitch'), @('Mixcloud', 'Mixcloud'), @('Qobuz', 'Qobuz'), @('Netflix', 'Netflix'), @('Kick', 'Kick'))
function Get-BrowserSite([string]$proc) {
    $titles = @()
    try { $titles = @(Get-Process -Name $proc -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle } | ForEach-Object { $_.MainWindowTitle }) } catch {}
    # the window whose title holds the song is the one playing
    $t0 = [string]$M.Title
    if ($t0.Length -ge 3) { $hit = @($titles | Where-Object { $_.IndexOf($t0, [StringComparison]::OrdinalIgnoreCase) -ge 0 }); if ($hit.Count) { $titles = $hit + $titles } }
    foreach ($tt in $titles) { foreach ($sn in $SiteNames) { if ($tt -match ('(^|[\s\-|' + [char]0x2013 + [char]0x00B7 + '])' + [Regex]::Escape($sn[0]) + '(\s|$|[\-|])')) { return $sn[1] } } }
    return ''
}
$SourceIcons = @{ Spotify = [string][char]0xE8D6; Browser = [string][char]0xE774; Video = [string][char]0xE714; Other = [string][char]0xE8D6 }
function Update-VideoBtn([bool]$isB) {
    $show = ($isB -or $VideoOn -or $PopOpen)
    $UI.VideoBtn.Visibility = $(if ($show) { 'Visible' } else { 'Collapsed' })
    # just the icon, so the badge and switcher have room; it says "On" while the video is showing
    $UI.VideoBtnText.Text = $(if ($VideoOn -or $PopOpen) { 'On' } else { '' })
    $UI.VideoBtnText.Margin = $(if ($VideoOn -or $PopOpen) { New-Object Windows.Thickness(5, 0, 0, 0) } else { New-Object Windows.Thickness(0) })
}
function Update-Source([switch]$Force) {
    if (-not $M.App) { $UI.SourceText.Text = ''; Anim $UI.SourceBadge $OP 0 200; return }
    $isB = (([string]$M.Proc).ToLowerInvariant() -match $BrowserIds)
    $site = $(if ($isB) { Get-BrowserSite ([string]$M.Proc) } else { '' })
    $lbl = $(if ($site) { $site } else { [string]$M.App })
    $M.Source = $lbl
    Update-VideoBtn $isB
    $UI.SourceSwitch.Visibility = $(if ([int]$M.SessCount -gt 1 -or $M.PinApp) { 'Visible' } else { 'Collapsed' })
    if ($UI.SourceText.Text -eq $lbl -and -not $Force) { return }
    $UI.SourceText.Text = $lbl
    $UI.SourceIcon.Text = $(if ($site -in 'YouTube', 'Twitch', 'Netflix', 'Kick') { $SourceIcons.Video } elseif ($isB -and -not $site) { $SourceIcons.Browser } else { $SourceIcons.Other })
    $UI.SourceBadge.ToolTip = $(if ($site) { 'Playing on ' + $site + ' in ' + $M.App } else { 'Playing in ' + $M.App }) + "`nClick to pick which player to show and control" + $(if ($M.PinApp) { ' (picked by you)' } else { '' })
    $UI.ArtBox.ToolTip = $UI.SourceBadge.ToolTip
    if (-not $M.Artist) { $UI.PillArtist.Text = $lbl; $UI.CardArtist.Text = $lbl }
    Keys $UI.SourceBadge $OP @(@(0, 0), @(320, 1, 'Soft'))
}
# switch which player the widget shows (and controls: play, skip, shuffle, repeat, art, lyrics). With more than one
# player open, the badge on the art gets a small arrow; click it to pick. "Automatic" goes back to choosing by itself.
$UI.SourceBadge.Cursor = [Windows.Input.Cursors]::Hand
$SrcPop = New-Object Windows.Controls.Primitives.Popup
$SrcPop.AllowsTransparency = $true; $SrcPop.StaysOpen = $false; $SrcPop.Placement = 'Bottom'; $SrcPop.PlacementTarget = $UI.SourceBadge; $SrcPop.VerticalOffset = 6
function Show-SourcePicker {
    if (-not $M.Mgr) { return }
    $list = @(); try { $list = @($M.Mgr.GetSessions() | Where-Object { $_ }) } catch {}
    $box = New-Object Windows.Controls.Border; $box.CornerRadius = New-Object Windows.CornerRadius(14); $box.Background = Brush '#F2141318'; $box.BorderBrush = Brush '#26FFFFFF'; $box.BorderThickness = New-Object Windows.Thickness(1); $box.Padding = New-Object Windows.Thickness(6)
    $sh = New-Object Windows.Media.Effects.DropShadowEffect; $sh.BlurRadius = 18; $sh.ShadowDepth = 4; $sh.Opacity = 0.5; $box.Effect = $sh
    $sp = New-Object Windows.Controls.StackPanel; $sp.MinWidth = 210; $box.Child = $sp
    $hd = New-Object Windows.Controls.TextBlock; $hd.Text = 'SHOW AND CONTROL'; $hd.Foreground = Brush '#77747F'; $hd.FontSize = 10; $hd.FontWeight = [Windows.FontWeights]::SemiBold; $hd.Margin = New-Object Windows.Thickness(8, 4, 0, 6); [void]$sp.Children.Add($hd)
    $rows = @(@{ Id = ''; Name = 'Automatic'; Sub = 'Music first, whatever''s playing'; Play = $false })
    foreach ($c in $list) {
        $id = [string]$c.SourceAppUserModelId; $inf = App-Info $id
        $ti = ''; try { $pp0 = Wait-WinRT ($c.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties]); if ($pp0) { $ti = [string]$pp0.Title + $(if ($pp0.Artist) { '  ' + [char]0x00B7 + '  ' + $pp0.Artist } else { '' }) } } catch {}
        $pl = $false; try { $pl = ($c.GetPlaybackInfo().PlaybackStatus.ToString() -eq 'Playing') } catch {}
        $rows += @{ Id = $id; Name = $inf.Name; Sub = $(if ($ti) { $ti } else { 'Nothing playing' }); Play = $pl }
    }
    foreach ($r in $rows) {
        $on = $(if ($r.Id) { [string]$M.PinApp -eq $r.Id } else { -not $M.PinApp })
        $b = New-Object Windows.Controls.Border; $b.CornerRadius = New-Object Windows.CornerRadius(9); $b.Padding = New-Object Windows.Thickness(10, 6, 10, 6); $b.Margin = New-Object Windows.Thickness(0, 0, 0, 2); $b.Cursor = [Windows.Input.Cursors]::Hand; $b.Tag = $r.Id
        $b.Background = Brush $(if ($on) { '#22FFFFFF' } else { '#00FFFFFF' })
        $rg = New-Object Windows.Controls.StackPanel
        $t1 = New-Object Windows.Controls.TextBlock; $t1.Text = $r.Name + $(if ($r.Play) { '   ' + [char]0x25CF } else { '' }); $t1.Foreground = Brush $(if ($on) { (Acc) } else { '#F4F4F8' }); $t1.FontSize = 12.5; $t1.FontWeight = [Windows.FontWeights]::SemiBold
        $t2 = New-Object Windows.Controls.TextBlock; $t2.Text = $r.Sub; $t2.Foreground = Brush '#8D8A98'; $t2.FontSize = 10.5; $t2.TextTrimming = 'CharacterEllipsis'; $t2.MaxWidth = 230
        [void]$rg.Children.Add($t1); [void]$rg.Children.Add($t2); $b.Child = $rg
        $b.Add_MouseEnter({ param($src, $e) if ($src.Background.Color.A -lt 0x22) { $src.Background = Brush '#14FFFFFF' } })
        $b.Add_MouseLeave({ param($src, $e) if ($src.Background.Color.A -lt 0x22) { $src.Background = Brush '#00FFFFFF' } })
        $b.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; $M.PinApp = [string]$src.Tag; $SrcPop.IsOpen = $false; $M.Key = ''; Poll-Media; Update-Source -Force })
        [void]$sp.Children.Add($b)
    }
    $SrcPop.Child = $box; $SrcPop.IsOpen = $true
}
# opens when you let go of the click (opening on press made it close again as soon as the button came up)
$UI.SourceBadge.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true })
$SrcClosedAt = [DateTime]::MinValue
$SrcPop.Add_Closed({ $script:SrcClosedAt = [DateTime]::Now })
# a click on the badge while the list is open just closes it
$UI.SourceBadge.Add_MouseLeftButtonUp({ param($src, $e) $e.Handled = $true; if ($SrcPop.IsOpen) { $SrcPop.IsOpen = $false } elseif (([DateTime]::Now - $SrcClosedAt).TotalMilliseconds -gt 350) { Show-SourcePicker } })
$srcTimer = New-Object Windows.Threading.DispatcherTimer
$srcTimer.Interval = [TimeSpan]::FromSeconds(3)
$srcTimer.Add_Tick({ try { if ($M.App -and $S.Expanded -and ([string]$M.Proc).ToLowerInvariant() -match $BrowserIds) { Update-Source } } catch {} })
$srcTimer.Start()

function Fmt([double]$sec) {
    if ($sec -lt 0 -or [double]::IsNaN($sec)) { $sec = 0 }
    $t = [TimeSpan]::FromSeconds([Math]::Floor($sec))
    if ($t.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds) }
    return ('{0}:{1:00}' -f [int][Math]::Floor($t.TotalMinutes), $t.Seconds)
}

function Get-Pos {
    $p = $M.PosBase
    if ($M.Playing) { $p += ([DateTime]::Now - $M.PosAt).TotalSeconds }
    if ($M.Dur -gt 0) { $p = [Math]::Min($p, $M.Dur) }
    return [Math]::Max(0, $p)
}

function Set-Art($bmp) {
    if ($bmp) {
        # new artwork arrives through a soft blur
        $UI.ArtBack.Source = $UI.ArtFront.Source
        $UI.ArtFront.Source = $bmp
        $UI.ArtFront.Opacity = 0
        Keys $UI.ArtFront $OP @(@(0, 0), @(520, 1, 'Soft'))
        Keys $UI.ArtBlur ([Windows.Media.Effects.BlurEffect]::RadiusProperty) @(@(0, 22), @(650, 0, 'Out'))
        Anim $UI.ArtMark $OP 0 300
        $UI.PillArt.ImageSource = $bmp
        # backdrop: the art shrunk to a few pixels and stretched back up = a smooth, cheap blur
        try {
            $tiny = New-Object Windows.Media.Imaging.TransformedBitmap($bmp, (New-Object Windows.Media.ScaleTransform((18.0 / $bmp.PixelWidth), (18.0 / $bmp.PixelHeight))))
            $tiny.Freeze()
            # the old art stays underneath while the new one fades in over it
            if ($UI.Backdrop.Source -and $UI.Backdrop.Opacity -gt 0.05) {
                $UI.Backdrop2.BeginAnimation($OP, $null); $UI.Backdrop2.Source = $UI.Backdrop.Source; $UI.Backdrop2.Opacity = $UI.Backdrop.Opacity
                Keys $UI.Backdrop2 $OP @(@(0, $UI.Backdrop2.Opacity), @(950, $UI.Backdrop2.Opacity, 'Linear'), @(1300, 0, 'Soft'))
            }
            $UI.Backdrop.Source = $tiny
            Keys $UI.Backdrop $OP @(@(0, 0), @(950, 1, 'Soft'))
            Anim $UI.Shade $OP 1 500
        } catch {}
        Set-Tint $bmp
    } else {
        $UI.ArtFront.Source = $null; $UI.ArtBack.Source = $null
        Anim $UI.ArtMark $OP 0.85 300
        $UI.PillArt.ImageSource = $markBmp
        Anim $UI.Tint $OP 0 500; Anim $UI.Backdrop $OP 0 500; Anim $UI.Shade $OP 0 500
        Set-AlbumColour $null
    }
}

# album colour for the visualizer, bars, seek bar and play-button glow (white when there's no art)
# a new song's colour doesn't jump in: it glides from the old one over about a second, and everything
# that follows the album colour (buttons, sliders, visualizer, glow, full EQ, minimized logo) glides with it
$AlbumTw = @{ From = $null; To = $null; Has = $false; Start = [DateTime]::MinValue; Ms = 950; Now = $null }
$albumTimer = New-Object Windows.Threading.DispatcherTimer
$albumTimer.Interval = [TimeSpan]::FromMilliseconds(30)
$albumTimer.Add_Tick({
    try {
        $q = [Math]::Min(1.0, ([DateTime]::Now - $AlbumTw.Start).TotalMilliseconds / $AlbumTw.Ms)
        $ez = 0.5 - 0.5 * [Math]::Cos([Math]::PI * $q)
        $f = $AlbumTw.From; $t = $AlbumTw.To
        $mix = [Windows.Media.Color]::FromRgb([byte]($f.R + ($t.R - $f.R) * $ez), [byte]($f.G + ($t.G - $f.G) * $ez), [byte]($f.B + ($t.B - $f.B) * $ez))
        $AlbumTw.Now = $mix
        Apply-AlbumColour $mix ($AlbumTw.Has -or $q -lt 1)
        if ($S.AccentMode -eq 'Album') { Update-ModeButtons; Update-LyricsBtn; Draw-VolColour; Update-Seg }
        if ($q -ge 1) { $albumTimer.Stop(); Apply-AlbumColour $t $AlbumTw.Has; if ($S.AccentMode -eq 'Album') { Refresh-Accent } }
    } catch { $albumTimer.Stop() }
})
function Set-AlbumColour($c) {
    if ($c) {
        $light = [Windows.Media.Color]::FromRgb([byte]($c.R + (255 - $c.R) * 0.5), [byte]($c.G + (255 - $c.G) * 0.5), [byte]($c.B + (255 - $c.B) * 0.5))
    } else { $light = [Windows.Media.Color]::FromRgb(242, 242, 246) }
    $from = $(if ($AlbumTw.Now) { $AlbumTw.Now } else { $light })
    $AlbumTw.From = $from; $AlbumTw.To = $light; $AlbumTw.Has = [bool]$c; $AlbumTw.Start = [DateTime]::Now
    $albumTimer.Stop(); $albumTimer.Start()
}
# the widget's background look: album art, plain dark, frosted glass, or a solid custom colour.
# (Mix-Col is the shared colour helper defined later in the file.)
function Apply-BgStyle {
    $st = [string]$S.BgStyle; if (-not $st) { $st = 'album' }
    $showArt = ($st -eq 'album'); $S.ArtBg = $showArt
    $vis = $(if ($showArt) { 'Visible' } else { 'Collapsed' })
    foreach ($el in $UI.Backdrop, $UI.Backdrop2, $UI.Shade, $UI.Tint) { $el.Visibility = $vis }
    # Never leave the OS acrylic blur on: on some Windows builds it fills the whole window rectangle (a dark box
    # around the widget) instead of masking to the rounded shape. We always clear it and paint the look ourselves.
    try { [UmMirror]::Blur((New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle, $false, 0) } catch {}
    $bgg = New-Object Windows.Media.LinearGradientBrush
    $bgg.StartPoint = New-Object Windows.Point(0, 0); $bgg.EndPoint = New-Object Windows.Point(0, 1)
    if ($st -eq 'glass') {
        # a see-through frosted panel tinted with your colour: translucent so your desktop shows through it, with a
        # soft lift at the top edge and a touch darker at the bottom so the white text and controls stay readable
        $c = [Windows.Media.Color](Col ([string]$S.BgColor))
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop((Mix-Col $c 0.26 255 255 255 0x8A), 0)))
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop((Mix-Col $c 0.28 8 8 12 0xBA), 1)))
    } elseif ($st -eq 'color') {
        # a solid panel in your colour, darkened toward the bottom so the controls stay readable
        $c = [Windows.Media.Color](Col ([string]$S.BgColor))
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop((Mix-Col $c 0.30 8 8 12 0xF2), 0)))
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop((Mix-Col $c 0.60 8 8 12 0xF7), 1)))
    } else {
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop(([Windows.Media.Color]::FromArgb(0xF2, 0x16, 0x15, 0x19)), 0)))
        $bgg.GradientStops.Add((New-Object Windows.Media.GradientStop(([Windows.Media.Color]::FromArgb(0xF7, 0x0B, 0x0B, 0x0E)), 1)))
    }
    $bgg.Freeze(); $UI.Shell.Background = $bgg
    try { $UI.Shell.Opacity = $(if ($null -ne $S.BgOpacity) { [double]$S.BgOpacity } else { 1.0 }) } catch {}
}
function Apply-AlbumColour($light, [bool]$has) {
    $c = $(if ($has) { $light } else { $null })
    $br = New-Object Windows.Media.SolidColorBrush($light); $br.Freeze()
    foreach ($bar in $Viz.Bars) { $bar.Fill = $br }
    foreach ($bar in $Viz.Pill) { $bar.Fill = $br }
    if ($c) {
        $sg = New-Object Windows.Media.LinearGradientBrush
        $sg.StartPoint = New-Object Windows.Point(0, 0); $sg.EndPoint = New-Object Windows.Point(1, 0)
        $sg.GradientStops.Add((New-Object Windows.Media.GradientStop(([Windows.Media.Color]::FromRgb(236, 236, 242)), 0)))
        $sg.GradientStops.Add((New-Object Windows.Media.GradientStop($light, 1)))
        $UI.SeekFill.Background = $sg
    } else { $UI.SeekFill.Background = $window.FindResource('Chrome') }
    $UI.PlayGlow.Color = $light
    $UI.PlayGlow.Opacity = $(if ($c) { 0.55 } else { 0.3 })
    $M.AlbumHex = $(if ($c) { '#{0:X2}{1:X2}{2:X2}' -f $light.R, $light.G, $light.B } else { $null })
    if ([string]$S.BtnStyle -eq 'accent') { try { Apply-ButtonStyle } catch {} }
    if ($MiniOn) { Set-OrbColour }
    if ($S.LyricColor -eq 'album') { Recolour-Lyrics }
}

function Set-Tint($bmp) {
    try {
        $small = New-Object Windows.Media.Imaging.TransformedBitmap($bmp, (New-Object Windows.Media.ScaleTransform((8.0 / $bmp.PixelWidth), (8.0 / $bmp.PixelHeight))))
        $conv = New-Object Windows.Media.Imaging.FormatConvertedBitmap($small, [Windows.Media.PixelFormats]::Bgra32, $null, 0)
        $w = $conv.PixelWidth; $h = $conv.PixelHeight
        $px = New-Object byte[] ($w * $h * 4)
        $conv.CopyPixels($px, $w * 4, 0)
        $rr = 0.0; $gg = 0.0; $bb = 0.0; $nn = 0.0
        for ($i = 0; $i -lt $px.Length; $i += 4) {
            $mx = [Math]::Max($px[$i + 2], [Math]::Max($px[$i + 1], $px[$i])); $mn = [Math]::Min($px[$i + 2], [Math]::Min($px[$i + 1], $px[$i]))
            $wgt = 1 + ($mx - $mn) / 32.0          # favour colourful pixels over greys
            $rr += $px[$i + 2] * $wgt; $gg += $px[$i + 1] * $wgt; $bb += $px[$i] * $wgt; $nn += $wgt
        }
        $cr = [byte]([Math]::Min(255, $rr / $nn * 0.55)); $cg = [byte]([Math]::Min(255, $gg / $nn * 0.55)); $cb = [byte]([Math]::Min(255, $bb / $nn * 0.55))
        $ta = [Windows.Media.Color]::FromArgb(170, $cr, $cg, $cb); $tb2 = [Windows.Media.Color]::FromArgb(40, $cr, $cg, $cb)
        if ($UI.Tint.Opacity -lt 0.05) { $UI.TintA.Color = $ta; $UI.TintB.Color = $tb2 }
        else {
            foreach ($pair in @(@($UI.TintA, $ta), @($UI.TintB, $tb2))) {
                $ca = New-Object Windows.Media.Animation.ColorAnimation
                $ca.To = $pair[1]; $ca.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(950)); $ca.EasingFunction = New-Ease 'Soft'
                $pair[0].BeginAnimation([Windows.Media.GradientStop]::ColorProperty, $ca)
            }
        }
        Anim $UI.Tint $OP 1 700 0 'Soft'
        $raw = [Windows.Media.Color]::FromRgb([byte]([Math]::Min(255, $rr / $nn)), [byte]([Math]::Min(255, $gg / $nn)), [byte]([Math]::Min(255, $bb / $nn)))
        Set-AlbumColour $raw
    } catch {}
}

# The cover picture comes back as a bare Windows interface that PowerShell can't call directly
# (it silently returns nothing), so every step goes through .NET reflection, which can.
function Log-Art([string]$msg) { if ($DebugLog) { Write-Log 'art' $msg } }
# tidy up: old scattered debug files and leftover temporary downloads
try {
    foreach ($old in 'art.log', 'viz.log', 'video.log', 'launcher.log', 'update.log', 'chrome-fix.done', 'chrome-fix2.done') {
        $oldPath = Join-Path $DataDir $old; if (Test-Path $oldPath) { Remove-Item $oldPath -Force -ErrorAction SilentlyContinue }
    }
    Get-ChildItem -Path $env:TEMP -Filter 'unmusique-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
} catch {}

function Load-Thumbnail($props) {
    try {
        $ref = $props.Thumbnail
        if (-not $ref) { Log-Art 'no thumbnail from the player yet'; return $null }
        $openRead = [Windows.Storage.Streams.IRandomAccessStreamReference].GetMethod('OpenReadAsync')
        $openOp = $openRead.Invoke($ref, $null)
        $ras = Wait-WinRT $openOp ([Windows.Storage.Streams.IRandomAccessStreamWithContentType]) 3000
        if (-not $ras) { Log-Art 'OpenReadAsync gave nothing'; return $null }
        $asStream = [System.IO.WindowsRuntimeStreamExtensions].GetMethod('AsStreamForRead', [type[]]@([Windows.Storage.Streams.IInputStream]))
        $net = $asStream.Invoke($null, @($ras))
        $ms = New-Object IO.MemoryStream
        $net.CopyTo($ms)
        try { $net.Dispose() } catch {}
        if ($ms.Length -lt 64) { Log-Art ('picture too small: ' + $ms.Length + ' bytes'); return $null }
        $ms.Position = 0
        $bmp = New-Object Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit(); $bmp.CacheOption = 'OnLoad'; $bmp.StreamSource = $ms; $bmp.EndInit(); $bmp.Freeze()
        if ($bmp.PixelWidth -lt 2) { Log-Art 'picture did not decode'; return $null }
        return $bmp
    } catch {
        $ex = $_.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        Log-Art ('failed: ' + $ex.GetType().Name + ': ' + $ex.Message)
        return $null
    }
}

function Set-Nothing {
    $M.Key = ''; $M.Sess = $null; $M.Playing = $false; $M.Dur = 0; $M.PosBase = 0
    $UI.PillTitle.Text = 'Nothing playing'; $UI.PillArtist.Text = 'Unmusique'
    $UI.CardTitle.Text = 'Nothing playing'; $UI.CardArtist.Text = 'Play something in Spotify, a browser or any player'
    $UI.SourceText.Text = ''; Anim $UI.SourceBadge $OP 0 200
    Set-Art $null
    Set-PlayIcon
    Clear-Lyrics
}

# Which player to show: music apps (Spotify, Apple Music, Media Player...) win over browser videos.
# Order: music app playing > browser playing > music app paused > browser paused. Ties keep whatever is already shown.
$BrowserIds = 'chrome|msedge|firefox|opera|brave|vivaldi|arc|librewolf|waterfox|zen|thorium|yandex|iexplore|browser'
function Pick-Session($mgr) {
    $all0 = @(); try { $all0 = @($mgr.GetSessions() | Where-Object { $_ }) } catch {}
    $M.SessCount = $all0.Count
    if ($M.PinApp) {
        foreach ($c0 in $all0) { if ([string]$c0.SourceAppUserModelId -eq [string]$M.PinApp) { return $c0 } }
        $M.PinApp = ''   # that player closed: back to choosing automatically
    }
    if (-not $S.MusicFirst) { try { return $mgr.GetCurrentSession() } catch { return $null } }
    $best = $null; $bestRank = -1
    $sysSess = $null; try { $sysSess = $mgr.GetCurrentSession() } catch {}
    $list = @(); try { $list = @($mgr.GetSessions()) } catch {}
    if (-not $list.Count) { return $sysSess }
    foreach ($cand in $list) {
        if (-not $cand) { continue }
        $isPlay = $false; try { $isPlay = ($cand.GetPlaybackInfo().PlaybackStatus.ToString() -eq 'Playing') } catch {}
        $isWeb = ([string]$cand.SourceAppUserModelId).ToLowerInvariant() -match $BrowserIds
        $rank = $(if ($isPlay) { 20 } else { 0 }) + $(if ($isWeb) { 0 } else { 10 })
        if ($isPlay -and $isWeb) { $rank = 15 }                  # a playing video still beats a paused song
        if ($M.Sess -and $cand.SourceAppUserModelId -eq $M.Sess.SourceAppUserModelId) { $rank += 0.5 }   # don't flicker between equals
        elseif ($sysSess -and $cand.SourceAppUserModelId -eq $sysSess.SourceAppUserModelId) { $rank += 0.25 }
        if ($rank -gt $bestRank) { $best = $cand; $bestRank = $rank }
    }
    return $best
}

# when you tap play/pause, the player takes a moment to actually change. Until it reports the state you asked for
# (or ~2 s pass), ignore a reading that still says the old state, so the button doesn't flicker back and forth.
function Set-PlayingFrom([bool]$real) {
    if ($null -ne $M.PlayWantAt -and ([DateTime]::Now - $M.PlayWantAt).TotalSeconds -lt 2) {
        if ($real -eq $M.PlayWant) { $M.PlayWantAt = $null }   # the player caught up: back to normal
        else { return }                                        # still catching up: keep what you asked for
    }
    $M.Playing = $real
}
function Poll-Media([switch]$Quick) {
    if (-not $WinRtAsTask) { return }
    try {
        # light: right after a play/pause click. Only the cheap synchronous calls, so the UI never stalls (no stutter).
        if ($Quick) {
            $sess = $M.Sess; if (-not $sess) { return }
            $pb = $sess.GetPlaybackInfo(); $tl = $sess.GetTimelineProperties()
            Set-PlayingFrom ($pb.PlaybackStatus.ToString() -eq 'Playing')
            if (-not $M.SeekDrag) {
                $rawPos = $tl.Position.TotalSeconds; $at = $tl.LastUpdatedTime.LocalDateTime; $nowT = [DateTime]::Now
                if ($at.Year -lt 2000 -or $at -gt $nowT.AddSeconds(1)) { $at = $nowT }
                $M.RawPos = $rawPos; $M.RawAt = $at; $M.RawPlaying = $M.Playing; $M.PosBase = $rawPos; $M.PosAt = $at
            }
            Set-PlayIcon
            return
        }
        if (-not $M.Mgr) {
            $M.Mgr = Wait-WinRT ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) `
                                ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
        }
        $sess = if ($M.Mgr) { Pick-Session $M.Mgr } else { $null }
        if (-not $sess) { if ($M.Key -ne '<none>') { Set-Nothing; $M.Key = '<none>' }; return }
        $M.Sess = $sess
        $props = Wait-WinRT ($sess.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
        if (-not $props -or -not $props.Title) { return }

        $pb = $sess.GetPlaybackInfo()
        $tl = $sess.GetTimelineProperties()
        Set-PlayingFrom ($pb.PlaybackStatus.ToString() -eq 'Playing')
        if (-not $M.SeekDrag) {
            # The player reports "position X, measured at time T". Spotify sometimes moves X without moving T,
            # which made lyrics run ahead. So: only re-anchor when X or T actually changes, and if X moved but T is
            # stale, treat X as measured just now.
            $rawPos = $tl.Position.TotalSeconds
            $at = $tl.LastUpdatedTime.LocalDateTime
            $nowT = [DateTime]::Now
            if ($at.Year -lt 2000 -or $at -gt $nowT.AddSeconds(1)) { $at = $nowT }
            $changed = ($rawPos -ne $M.RawPos) -or ($at -ne $M.RawAt) -or ($M.Playing -ne $M.RawPlaying)
            if ($changed) {
                if ($rawPos -ne $M.RawPos -and $at -eq $M.RawAt -and ($nowT - $at).TotalSeconds -gt 1.5) { $at = $nowT }
                $M.RawPos = $rawPos; $M.RawAt = $tl.LastUpdatedTime.LocalDateTime; $M.RawPlaying = $M.Playing
                $M.PosBase = $rawPos; $M.PosAt = $at
                # if the extrapolated time is clearly impossible, trust the raw position from now
                $guess = $rawPos + $(if ($M.Playing) { ($nowT - $at).TotalSeconds } else { 0 })
                $durNow = ($tl.EndTime - $tl.StartTime).TotalSeconds
                if ($durNow -gt 0 -and $guess -gt $durNow + 1) { $M.PosAt = $nowT }
            }
        }
        $M.Dur = ($tl.EndTime - $tl.StartTime).TotalSeconds
        $ctl = $pb.Controls
        $M.CanShuffle = [bool]$ctl.IsShuffleEnabled
        $M.CanRepeat = [bool]$ctl.IsRepeatEnabled
        if ([DateTime]::Now -gt $M.ModeHold) {
            if ($null -ne $pb.IsShuffleActive) { $M.Shuffle = [bool]$pb.IsShuffleActive }
            if ($null -ne $pb.AutoRepeatMode) { $M.Repeat = [int]$pb.AutoRepeatMode }
        }
        Set-PlayIcon; Update-ModeButtons

        $key = ($sess.SourceAppUserModelId + '|' + $props.Artist + '|' + $props.Title)
        if ($key -ne $M.Key) {
            $M.Key = $key
            $info = App-Info $sess.SourceAppUserModelId
            $M.App = $info.Name; $M.Proc = $info.Proc
            try { Update-ActiveEq } catch {}
            $M.Title = [string]$props.Title; $M.Artist = [string]$props.Artist
            $UI.PillTitle.Text = $M.Title; $UI.PillArtist.Text = $(if ($M.Artist) { $M.Artist } else { $M.App })
            $UI.CardTitle.Text = $M.Title; $UI.CardArtist.Text = $(if ($M.Artist) { $M.Artist } else { $M.App })
            foreach ($tb in $UI.CardTitle, $UI.CardArtist, $UI.PillTitle, $UI.PillArtist) { $tb.Opacity = 0; Anim $tb $OP 1 420 0 'Soft' }
            $M.ArtTries = 8
            Refresh-Volume
            try { Update-Source -Force } catch {}
            Start-Lyrics
        }
        if ($M.ArtTries -gt 0) {
            $bmp = Load-Thumbnail $props
            if ($bmp) { $M.ArtTries = 0; Set-Art $bmp }
            else { $M.ArtTries--; if ($M.ArtTries -eq 0) { Set-Art $null } }
        }
    } catch {}
}

function Set-PlayIcon {
    $UI.PlayBtn.Content = $(if ($M.Playing) { [string][char]0xE769 } else { [string][char]0xE768 })
}

function Update-ModeButtons {
    $offBg = $(if ($BtnLook) { New-Object Windows.Media.SolidColorBrush $BtnLook.Bg } else { Brush '#1FFFFFFF' })
    $UI.ShuffleBtn.Background = $(if ($M.Shuffle -and $M.CanShuffle) { Brush (Acc 'CC') } else { $offBg })
    $UI.RepeatBtn.Background = $(if ($M.Repeat -gt 0 -and $M.CanRepeat) { Brush (Acc 'CC') } else { $offBg })
    $UI.ShuffleBtn.Opacity = $(if ($M.CanShuffle) { 1.0 } else { 0.35 })
    $UI.RepeatBtn.Opacity = $(if ($M.CanRepeat) { 1.0 } else { 0.35 })
    $who = if ($M.App) { $M.App } else { 'This app' }
    $UI.ShuffleBtn.ToolTip = $(if ($M.CanShuffle) { 'Shuffle' } else { "$who doesn't let other apps change shuffle" })
    $UI.SmartBadge.Visibility = 'Collapsed'
    $UI.RepeatBtn.ToolTip = $(if ($M.CanRepeat) { 'Repeat: off, all, one' } else { "$who doesn't let other apps change repeat" })
    $UI.RepeatBtn.Content = $(if ($M.Repeat -eq 1) { [string][char]0xE8ED } else { [string][char]0xE8EE })
    $UI.RepeatBadge.Visibility = $(if ($M.Repeat -eq 1) { 'Visible' } else { 'Collapsed' })
}

function Media-Call([scriptblock]$action) {
    if (-not $M.Sess) { return }
    try { [void](& $action $M.Sess) } catch {}
    $pollSoon.Stop(); $pollSoon.Start()
}
$pollSoon = New-Object Windows.Threading.DispatcherTimer
$pollSoon.Interval = [TimeSpan]::FromMilliseconds(250)
$pollSoon.Add_Tick({ $pollSoon.Stop(); Poll-Media -Quick })

$UI.PlayBtn.Add_Click({
    $M.Playing = -not $M.Playing; $M.PlayWant = $M.Playing; $M.PlayWantAt = [DateTime]::Now
    $M.PosBase = Get-Pos; $M.PosAt = [DateTime]::Now; Set-PlayIcon
    Media-Call { param($x) $x.TryTogglePlayPauseAsync() } })
$UI.NextBtn.Add_Click({ Media-Call { param($x) $x.TrySkipNextAsync() } })
$UI.PrevBtn.Add_Click({ Media-Call { param($x) $x.TrySkipPreviousAsync() } })
$UI.ShuffleBtn.Add_Click({
    if (-not $M.CanShuffle) { return }
    $M.Shuffle = -not $M.Shuffle; $M.ModeHold = [DateTime]::Now.AddSeconds(2.5); Update-ModeButtons
    $want = $M.Shuffle
    Media-Call { param($x) $x.TryChangeShuffleActiveAsync($want) } })
$UI.RepeatBtn.Add_Click({
    if (-not $M.CanRepeat) { return }
    # Windows' values: 0 = off, 1 = this song, 2 = whole list. Cycle off -> list -> song -> off
    $M.Repeat = switch ($M.Repeat) { 0 { 2 } 2 { 1 } default { 0 } }
    $M.ModeHold = [DateTime]::Now.AddSeconds(2.5)
    Update-ModeButtons
    $mode = [Windows.Media.MediaPlaybackAutoRepeatMode]$M.Repeat
    Media-Call { param($x) $x.TryChangeAutoRepeatModeAsync($mode) } })

# seek bar
function Update-Seek {
    $pos = if ($M.SeekDrag -and $M.SeekPreview -ge 0) { [double]$M.SeekPreview } else { [double](Get-Pos) }
    $Sl.Seek.Tgt = $(if ($M.Dur -gt 0) { [Math]::Min([double]1.0, $pos / [double]$M.Dur) } else { [double]0.0 })
    $Sl.Seek.Fast = $M.SeekDrag
    # normal playback creeps forward a hair each frame: draw it straight, no easing loop needed
    if (-not $M.SeekDrag -and [Math]::Abs([double]$Sl.Seek.Tgt - [double]$Sl.Seek.Disp) -lt 0.02) { if ($Sl.Seek.Disp -ne $Sl.Seek.Tgt) { $Sl.Seek.Disp = [double]$Sl.Seek.Tgt; Draw-Slider $Sl.Seek } }
    elseif ($window.IsVisible -and $S.Expanded) { Start-Smooth }
    $UI.PosText.Text = Fmt $pos
    $UI.DurText.Text = $(if ($S.TimeLeft -and $M.Dur -gt 0) { '-' + (Fmt ([double]$M.Dur - $pos)) } else { Fmt $M.Dur })
}
function Seek-FromX([double]$x) {
    $w = $UI.SeekTrack.ActualWidth
    if ($w -le 0 -or $M.Dur -le 0) { return }
    $M.SeekPreview = [Math]::Min([double]1.0, [Math]::Max([double]0.0, ([double]$x - 6.5) / [Math]::Max(1.0, $w - 13))) * [double]$M.Dur
    Update-Seek
    # scrub: the song follows the bar while you drag (a few jumps a second so the player keeps up)
    if ($M.SeekDrag -and ([DateTime]::Now - $M.SeekSentAt).TotalMilliseconds -ge 140) {
        $M.SeekSentAt = [DateTime]::Now
        $scrubTo = [double]$M.SeekPreview
        if ($M.Sess) { try { [void]$M.Sess.TryChangePlaybackPositionAsync([long]($scrubTo * 10000000)) } catch {} }
        $Ly.Current = -2
    }
}
$UI.SeekTrack.Add_MouseLeftButtonDown({ param($src, $e)
    $M.SeekDrag = $true; [void]$UI.SeekTrack.CaptureMouse(); Seek-FromX ($e.GetPosition($UI.SeekTrack).X); $e.Handled = $true })
$UI.SeekTrack.Add_MouseMove({ param($src, $e) if ($M.SeekDrag) { Seek-FromX ($e.GetPosition($UI.SeekTrack).X) } })
$UI.SeekTrack.Add_MouseLeftButtonUp({ param($src, $e)
    if ($M.SeekDrag) {
        $M.SeekDrag = $false; $UI.SeekTrack.ReleaseMouseCapture()
        if ($M.SeekPreview -ge 0) {
            $target = $M.SeekPreview
            $M.PosBase = $target; $M.PosAt = [DateTime]::Now; $M.SeekPreview = -1
            Media-Call { param($x) $x.TryChangePlaybackPositionAsync([long]($target * 10000000)) }
            $Ly.Current = -2
        }
        if (-not $UI.SeekTrack.IsMouseOver) { Hover-Slider $UI.SeekBg $UI.SeekFill $UI.SeekThumb $UI.SeekThumbScale 4 6 $false $false }
    }
    $e.Handled = $true })

# volume of the app that's playing (or the whole PC if that app can't be found)
function Draw-Volume {
    $Sl.Vol.Tgt = [double]$M.Vol
    $Sl.Vol.Fast = $M.VolDrag
    if ($window.IsVisible -and $S.Expanded) { Start-Smooth }
    $UI.MuteIcon.Text = $(if ($M.Vol -le 0.001) { [string][char]0xE74F } else { [string][char]0xE993 })
}
function Refresh-Volume {
    if (-not $AudioOk) { $UI.VolLabel.Text = ''; return }
    $found = $false
    if ($M.Proc) {
        # the app's own volume, on any device it plays to (its channel cable included)
        if ($RouteOk) { $rv = [UmRoute]::AppVolume($M.Proc); if ($rv -ge 0) { $M.Vol = $rv; $found = $true } }
        if (-not $found) { $v = [UmAudio]::GetVolume($M.Proc); if ($v -ge 0) { $M.Vol = $v; $found = $true } }
    }
    $M.AppVol = $found
    $UI.VolLabel.Text = $(if ($M.Proc) { $M.App + ' volume' } else { 'Volume' })
    $UI.VolTrack.ToolTip = $UI.VolLabel.Text
    Draw-Volume
}
function Vol-FromX([double]$x) {
    $w = $UI.VolTrack.ActualWidth
    if ($w -le 0) { return }
    $M.Vol = [Math]::Min([double]1.0, [Math]::Max([double]0.0, ([double]$x - 6.5) / [Math]::Max(1.0, $w - 13)))
    Draw-Volume
    Set-AppVol ([float]$M.Vol)
}
$UI.VolTrack.Add_MouseLeftButtonDown({ param($src, $e) $M.VolDrag = $true; [void]$UI.VolTrack.CaptureMouse(); Vol-FromX ($e.GetPosition($UI.VolTrack).X); $e.Handled = $true })
$UI.VolTrack.Add_MouseMove({ param($src, $e) if ($M.VolDrag) { Vol-FromX ($e.GetPosition($UI.VolTrack).X) } })
$UI.VolTrack.Add_MouseLeftButtonUp({ param($src, $e)
    $M.VolDrag = $false; $Sl.Vol.Fast = $false; $UI.VolTrack.ReleaseMouseCapture()
    if (-not $UI.VolTrack.IsMouseOver) { Hover-Slider $UI.VolBg $UI.VolFill $UI.VolThumb $UI.VolThumbScale 5 7 $false $false }
    $e.Handled = $true })
$UI.VolTrack.Add_SizeChanged({ Draw-Slider $Sl.Vol })
$UI.MuteIcon.Add_MouseLeftButtonDown({ param($src, $e)
    if ($M.Vol -gt 0.001) { $M.LastVol = $M.Vol; Vol-FromX 0 } else { $restore = if ($M.LastVol) { $M.LastVol } else { 0.5 }; Vol-FromX ($restore * $UI.VolTrack.ActualWidth) }
    $e.Handled = $true })


# ------------------------------------------------------------------ visualizer (moves with the real output level)
$VIZ_N = 28; $PILL_N = 5
$Viz = @{ Bars = @(); H = New-Object double[] $VIZ_N; Phase = New-Object double[] $VIZ_N; Shape = New-Object double[] $VIZ_N
          Pill = @(); PH = New-Object double[] $PILL_N; Level = 0.0; Rand = New-Object Random }
for ($i = 0; $i -lt $VIZ_N; $i++) {
    $r = New-Object Windows.Shapes.Rectangle
    $r.Width = 6; $r.RadiusX = 3; $r.RadiusY = 3; $r.Height = 4
    $r.Fill = Brush '#F2F2F6'; $r.Opacity = 0.92
    [Windows.Controls.Canvas]::SetLeft($r, $i * 10)
    [Windows.Controls.Canvas]::SetBottom($r, 0)
    [void]$UI.Viz.Children.Add($r)
    $Viz.Bars += $r
    $x = $i / ($VIZ_N - 1)
    $Viz.Shape[$i] = 0.55 + 0.45 * [Math]::Exp(-[Math]::Pow(($x - 0.28) / 0.33, 2)) - 0.25 * $x
    $Viz.Phase[$i] = $Viz.Rand.NextDouble() * 6.28
}
for ($i = 0; $i -lt $PILL_N; $i++) {
    $r = New-Object Windows.Shapes.Rectangle
    $r.Width = 3.5; $r.RadiusX = 1.75; $r.RadiusY = 1.75; $r.Height = 4
    $r.Fill = $window.FindResource('Chrome')
    [Windows.Controls.Canvas]::SetLeft($r, $i * 7)
    [void]$UI.PillBars.Children.Add($r)
    $Viz.Pill += $r
}

function Tick-Viz {
    $peak = Out-Peak
    if (-not $M.Playing) { $peak = 0 }
    $lvl = [Math]::Pow([Math]::Min(1, $peak * 1.35), 0.6)
    $Viz.Level += ($lvl - $Viz.Level) * $(if ($lvl -gt $Viz.Level) { 0.55 } else { 0.18 })
    $t = [Environment]::TickCount / 1000.0
    if ($S.Expanded -and $S.View -eq 'Player') {
        for ($i = 0; $i -lt $VIZ_N; $i++) {
            $wob = 0.62 + 0.38 * [Math]::Sin($t * (2.1 + $i * 0.17) + $Viz.Phase[$i]) * [Math]::Sin($t * 1.3 + $i * 0.9)
            $target = 4 + 64 * $Viz.Level * $Viz.Shape[$i] * (0.55 + 0.45 * $wob) * (0.85 + 0.3 * $Viz.Rand.NextDouble())
            $Viz.H[$i] += ($target - $Viz.H[$i]) * $(if ($target -gt $Viz.H[$i]) { 0.6 } else { 0.22 })
            $Viz.Bars[$i].Height = [Math]::Max(4, $Viz.H[$i])
        }
    } elseif (-not $S.Expanded) {
        for ($i = 0; $i -lt $PILL_N; $i++) {
            $wob = 0.5 + 0.5 * [Math]::Sin($t * (5.3 + $i * 1.7) + $i * 2.1)
            $target = 4 + 18 * [Math]::Max($Viz.Level, $(if ($M.Playing) { 0.18 } else { 0 })) * (0.4 + 0.6 * $wob)
            $Viz.PH[$i] += ($target - $Viz.PH[$i]) * 0.4
            $h = [Math]::Max(4, $Viz.PH[$i])
            $Viz.Pill[$i].Height = $h
            [Windows.Controls.Canvas]::SetTop($Viz.Pill[$i], (22 - $h) / 2)
        }
    }
}


# Compiled visualizer: runs on every screen refresh without going through PowerShell, so it stays smooth.
$VizFast = $false
try {
    Add-Type -AssemblyName System.Xaml
    $wpfRefs = @([Windows.UIElement].Assembly.Location, [Windows.Window].Assembly.Location, [Windows.DependencyObject].Assembly.Location,
                 [System.Xaml.XamlSchemaContext].Assembly.Location, 'System.dll')
    Add-Type -Language CSharp -ReferencedAssemblies $wpfRefs -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] public class UvEnumCo { }
[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUvEnum {
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IUvDevice device);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IUvDevice device);
}
[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUvDevice { [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o); }
[ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IUvMeter { [PreserveSig] int GetPeakValue(out float peak); }

public static class UmViz {
    public static bool Playing, ShowCard, ShowPill;
    static Rectangle[] bars, pill;
    static double[] h, ph, phase, shape, jit, jitTarget;
    static double level;
    static Random rnd = new Random();
    static DateTime last = DateTime.Now, meterAt = DateTime.MinValue, jitAt = DateTime.MinValue;
    static IUvMeter meter;
    static bool hooked;

    public static string MeterId = "";   // your real speakers ("" = Windows' default output)
    public static float ExtPeak = -1f;   // the level read by Unmusique's audio engine (-1 = read it here)
    static string meterOf = "";
    static float Peak() {
        try {
            if (meter == null || meterOf != MeterId || (DateTime.Now - meterAt).TotalSeconds > 4) {
                meterAt = DateTime.Now; meter = null; meterOf = MeterId;
                IUvEnum en = (IUvEnum)new UvEnumCo(); IUvDevice dev = null;
                if (MeterId != "" && (en.GetDevice(MeterId, out dev) != 0)) dev = null;
                if (dev != null || (en.GetDefaultAudioEndpoint(0, 1, out dev) == 0 && dev != null)) {
                    Guid g = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"); object o;
                    if (dev.Activate(ref g, 23, IntPtr.Zero, out o) == 0) meter = o as IUvMeter;
                }
            }
            float p = 0; if (meter != null) meter.GetPeakValue(out p); return p;
        } catch { meter = null; return 0f; }
    }

    public static void Start(Rectangle[] cardBars, Rectangle[] pillBars) {
        bars = cardBars; pill = pillBars;
        int n = bars.Length;
        h = new double[n]; phase = new double[n]; shape = new double[n]; jit = new double[n]; jitTarget = new double[n];
        ph = new double[pill.Length];
        for (int i = 0; i < n; i++) {
            double x = i / (double)(n - 1);
            shape[i] = 0.55 + 0.45 * Math.Exp(-Math.Pow((x - 0.28) / 0.33, 2)) - 0.25 * x;
            phase[i] = rnd.NextDouble() * 6.28; jit[i] = jitTarget[i] = 1;
        }
        if (!hooked) { CompositionTarget.Rendering += OnFrame; hooked = true; }
    }

    static void OnFrame(object sender, EventArgs e) {
        DateTime now = DateTime.Now;
        double dt = Math.Min(0.05, (now - last).TotalSeconds); last = now;
        if (bars == null || (!ShowCard && !ShowPill)) return;
        float peak = Playing ? (ExtPeak >= 0 ? ExtPeak : Peak()) : 0f;
        double lvl = Math.Pow(Math.Min(1.0, peak * 1.35), 0.6);
        level += (lvl - level) * (1 - Math.Exp(-dt * (lvl > level ? 30 : 7)));
        double t = Environment.TickCount / 1000.0;
        if ((now - jitAt).TotalMilliseconds > 85) {            // fresh random texture ~12x a second
            jitAt = now;
            for (int i = 0; i < jitTarget.Length; i++) jitTarget[i] = 0.8 + 0.4 * rnd.NextDouble();
        }
        if (ShowCard) {
            for (int i = 0; i < bars.Length; i++) {
                jit[i] += (jitTarget[i] - jit[i]) * (1 - Math.Exp(-dt * 14));
                double wob = 0.62 + 0.38 * Math.Sin(t * (2.1 + i * 0.17) + phase[i]) * Math.Sin(t * 1.3 + i * 0.9);
                double target = 4 + 64 * level * shape[i] * (0.55 + 0.45 * wob) * jit[i];
                h[i] += (target - h[i]) * (1 - Math.Exp(-dt * (target > h[i] ? 32 : 10)));
                bars[i].Height = Math.Max(4, h[i]);
            }
        }
        if (ShowPill) {
            for (int i = 0; i < pill.Length; i++) {
                double wob = 0.5 + 0.5 * Math.Sin(t * (5.3 + i * 1.7) + i * 2.1);
                double target = 4 + 18 * Math.Max(level, Playing ? 0.18 : 0) * (0.4 + 0.6 * wob);
                ph[i] += (target - ph[i]) * (1 - Math.Exp(-dt * 16));
                double hh = Math.Max(4, ph[i]);
                pill[i].Height = hh;
                Canvas.SetTop(pill[i], (22 - hh) / 2);
            }
        }
    }
}
'@
    [UmViz]::Start([Windows.Shapes.Rectangle[]]$Viz.Bars, [Windows.Shapes.Rectangle[]]$Viz.Pill)
    $VizFast = $true
} catch { $VizFast = $false; Write-Log 'visualizer' ($_ | Out-String) }

# Live YouTube video: mirrors the video playing in your browser into the card (background capture, ~15 fps)
$VideoOk = $false
try {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $mirrorRefs = $wpfRefs + @([System.Windows.Automation.AutomationElement].Assembly.Location, [System.Windows.Automation.ControlType].Assembly.Location)
    Add-Type -Language CSharp -ReferencedAssemblies $mirrorRefs -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Automation;
using System.Text.RegularExpressions;

public static class UmMirror {
    // which YouTube video the browser has open (read from its address bar), for Unmusique's own player
    public static volatile string VideoId = "";
    public static volatile bool PlayerMode;
    static AutomationElement urlEl; static IntPtr urlWnd = IntPtr.Zero; static DateTime urlAt = DateTime.MinValue;
    static readonly Regex IdRx = new Regex(@"(?:[?&]v=|youtu\.be/|/shorts/|/live/|/embed/)([A-Za-z0-9_-]{11})", RegexOptions.Compiled);
    static string ReadUrl(IntPtr h) {
        try {
            if (urlEl == null || urlWnd != h) {
                urlEl = null; urlWnd = h;
                var root = AutomationElement.FromHandle(h);
                var edit = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit);
                var named = new OrCondition(
                    new PropertyCondition(AutomationElement.NameProperty, "Address and search bar"),
                    new PropertyCondition(AutomationElement.AutomationIdProperty, "urlbar-input"),
                    new PropertyCondition(AutomationElement.NameProperty, "Search or enter address"),
                    new PropertyCondition(AutomationElement.NameProperty, "Search or enter web address"));
                urlEl = root.FindFirst(TreeScope.Descendants, new AndCondition(edit, named));
                if (urlEl == null) {
                    // other languages / browsers: any text box that holds a YouTube address
                    foreach (AutomationElement e in root.FindAll(TreeScope.Descendants, edit)) {
                        object vp;
                        if (e.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) {
                            string v = ((ValuePattern)vp).Current.Value;
                            if (v != null && v.IndexOf("youtu", StringComparison.OrdinalIgnoreCase) >= 0) { urlEl = e; break; }
                        }
                    }
                }
            }
            if (urlEl == null) return null;
            object p;
            if (urlEl.TryGetCurrentPattern(ValuePattern.Pattern, out p)) return ((ValuePattern)p).Current.Value;
        } catch { urlEl = null; }
        return null;
    }
    static void PollVideoId(IntPtr h) {
        if ((DateTime.Now - urlAt).TotalMilliseconds < 1200) return;
        urlAt = DateTime.Now;
        string u = ReadUrl(h);
        if (u == null) return;
        var m = IdRx.Match(u);
        if (m.Success) VideoId = m.Groups[1].Value;
    }
    public const int OW = 640, OH = 360;
    public static volatile bool Enabled;
    public static volatile bool Fresh;
    public static volatile string Status = "";
    public static IntPtr Hwnd = IntPtr.Zero;
    public static volatile string BrowserProc = "";
    static readonly object gate = new object();
    static byte[] outBuf = new byte[OW * OH * 4];
    static byte[] work = new byte[OW * OH * 4];
    static int blackHold; static double lastLum = 20;
    static Thread th;
    static int rx, ry, rw, rh; static bool haveRect;
    static float[] heat; static int[] prev; static int gw, gh, seen;
    const int CELL = 8;
    static int[] frame = new int[0];

    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int n);
    [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern IntPtr GetDesktopWindow();
    [DllImport("user32.dll")] static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flag);
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr h, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int i);
    // true when a real app is running full-screen in front (borderless or exclusive), so the widget gets out of its
    // way. A merely maximized window keeps its title bar, so it doesn't count (the widget stays put).
    public static bool ForegroundFullscreen() {
        try {
            IntPtr h = GetForegroundWindow();
            if (h == IntPtr.Zero || h == GetDesktopWindow() || h == GetShellWindow()) return false;
            int style = GetWindowLong(h, -16);
            if ((style & 0x00C00000) == 0x00C00000) return false;   // has a title bar: a normal or maximized window
            RECT r; if (!GetWindowRect(h, out r)) return false;
            IntPtr mon = MonitorFromWindow(h, 2);
            MONITORINFO mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            if (!GetMonitorInfo(mon, ref mi)) return false;
            return r.L <= mi.rcMonitor.L + 1 && r.T <= mi.rcMonitor.T + 1 && r.R >= mi.rcMonitor.R - 1 && r.B >= mi.rcMonitor.B - 1;
        } catch { return false; }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct AccentPolicy { public int AccentState; public int AccentFlags; public uint GradientColor; public int AnimationId; }
    [StructLayout(LayoutKind.Sequential)]
    struct WinCompAttrData { public int Attribute; public IntPtr Data; public int SizeOfData; }
    [DllImport("user32.dll")] static extern int SetWindowCompositionAttribute(IntPtr hwnd, ref WinCompAttrData data);
    // Frosted glass: ask the window manager to blur whatever is behind the window. The blur is masked by the
    // window's own per-pixel alpha, so it fills only where the widget is actually drawn (its rounded shape) and
    // leaves the transparent margins clear. abgr (0xAABBGGRR) tints the frost; on=false turns it off again.
    public static void Blur(IntPtr hwnd, bool on, uint abgr) {
        try {
            if (hwnd == IntPtr.Zero) return;
            AccentPolicy ac = new AccentPolicy();
            ac.AccentState = on ? 4 : 0;   // 4 = acrylic blur-behind, 0 = none
            ac.AccentFlags = on ? 2 : 0;
            ac.GradientColor = abgr;
            int sz = Marshal.SizeOf(typeof(AccentPolicy));
            IntPtr p = Marshal.AllocHGlobal(sz);
            Marshal.StructureToPtr(ac, p, false);
            WinCompAttrData d = new WinCompAttrData();
            d.Attribute = 19;   // WCA_ACCENT_POLICY
            d.Data = p; d.SizeOfData = sz;
            SetWindowCompositionAttribute(hwnd, ref d);
            Marshal.FreeHGlobal(p);
        } catch { }
    }
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr hdc);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr hdc, IntPtr o);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr o);
    [StructLayout(LayoutKind.Sequential)] struct BMIH { public int size, w, h; public short planes, bpp; public int comp, sizeImg, xp, yp, used, imp; }
    [DllImport("gdi32.dll")] static extern IntPtr CreateDIBSection(IntPtr hdc, ref BMIH bmi, uint usage, out IntPtr bits, IntPtr sec, uint off);
    [DllImport("gdi32.dll")] static extern bool BitBlt(IntPtr dst, int x, int y, int w, int h, IntPtr src, int sx, int sy, uint rop);
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
    static int[] small = new int[0];

    // is the video area actually showing on screen (nothing on top of it)?
    static bool OnScreen(RECT r) {
        int[] fx = { 8, rw / 2, rw - 8, 8, rw - 8 }, fy = { 8, rh / 2, 8, rh - 8, rh - 8 };
        for (int i = 0; i < fx.Length; i++) {
            var p = new POINT { X = r.L + rx + fx[i], Y = r.T + ry + fy[i] };
            IntPtr w = WindowFromPoint(p);
            if (w == IntPtr.Zero || GetAncestor(w, 2) != Hwnd) return false;
        }
        return true;
    }

    static readonly string[] Browsers = { "chrome", "msedge", "brave", "firefox", "opera", "opera_gx", "vivaldi", "arc", "chromium", "thorium",
        "browser" /* Yandex */, "zen", "librewolf", "waterfox", "floorp", "mercury", "duckduckgo", "comet", "iridium", "ungoogled-chromium",
        "epic", "maxthon", "sidekick", "whale", "cent", "torch", "slimjet", "avast secure browser", "avastbrowser", "ccleanerbrowser", "seamonkey", "palemoon" };

    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    public static void Start() {
        if (th != null) return;
        try { timeBeginPeriod(1); } catch { }   // precise frame timing
        th = new Thread(Loop); th.IsBackground = true; th.Priority = ThreadPriority.BelowNormal; th.Start();
    }

    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    public static bool Hidden;
    static IntPtr hidWnd = IntPtr.Zero; static int hidX, hidY;
    public static bool HideBrowser() {
        IntPtr h = Hwnd != IntPtr.Zero ? Hwnd : FindYouTube();
        if (h == IntPtr.Zero) return false;
        if (IsIconic(h)) ShowWindow(h, 4);            // un-minimize without stealing focus
        RECT r; GetWindowRect(h, out r);
        hidWnd = h; hidX = r.L; hidY = r.T;
        int right = GetSystemMetrics(76) + GetSystemMetrics(78);   // edge of all monitors
        SetWindowPos(h, IntPtr.Zero, right + 200, r.T, 0, 0, 0x0001 | 0x0004 | 0x0010);   // NOSIZE | NOZORDER | NOACTIVATE
        Hidden = true; return true;
    }
    public static void ShowBrowser() {
        if (hidWnd != IntPtr.Zero && IsWindow(hidWnd)) SetWindowPos(hidWnd, IntPtr.Zero, hidX, hidY, 0, 0, 0x0001 | 0x0004);
        Hidden = false; hidWnd = IntPtr.Zero;
    }

    public static void Focus() {
        if (Hidden) ShowBrowser();
        IntPtr h = Hwnd;
        if (h == IntPtr.Zero) return;
        if (IsIconic(h)) ShowWindow(h, 9);
        SetForegroundWindow(h);
    }

    public static void CopyTo(WriteableBitmap wb) {
        lock (gate) { wb.WritePixels(new Int32Rect(0, 0, OW, OH), outBuf, OW * 4, 0); Fresh = false; }
    }

    static IntPtr FindYouTube() {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            int len = GetWindowTextLength(h); if (len == 0) return true;
            var sb = new StringBuilder(len + 1); GetWindowText(h, sb, sb.Capacity);
            if (sb.ToString().IndexOf("YouTube", StringComparison.OrdinalIgnoreCase) < 0) return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            try {
                string pn = Process.GetProcessById((int)pid).ProcessName.ToLowerInvariant();
                foreach (var b in Browsers) if (pn == b) { found = h; BrowserProc = pn; return false; }
            } catch { }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    static void Loop() {
        IntPtr memDC = IntPtr.Zero, dib = IntPtr.Zero, old = IntPtr.Zero, bits = IntPtr.Zero;
        int bw = 0, bh = 0; DateTime lastFind = DateTime.MinValue; int blackRun = 0, tick = 0;
        IntPtr smallDC = IntPtr.Zero, sdib = IntPtr.Zero, sold = IntPtr.Zero, sbits = IntPtr.Zero; int sw = 0, sh = 0;
        while (true) {
            try {
                if (!Enabled) { Thread.Sleep(150); continue; }
                var t0 = DateTime.Now;
                if (Hwnd == IntPtr.Zero || !IsWindow(Hwnd) || (DateTime.Now - lastFind).TotalSeconds > 2) {
                    IntPtr f = FindYouTube(); lastFind = DateTime.Now;
                    if (f != Hwnd) { Hwnd = f; haveRect = false; heat = null; }
                }
                if (Hwnd == IntPtr.Zero) { VideoId = ""; Status = "Play a YouTube video in your browser\n(keep its tab open)"; Thread.Sleep(400); continue; }
                PollVideoId(Hwnd);
                if (PlayerMode) { Status = ""; Thread.Sleep(250); continue; }   // Unmusique is playing the video itself: no capturing needed
                if (IsIconic(Hwnd)) { Status = "Your browser is minimized\nUse the hide-browser button instead of minimizing"; Thread.Sleep(400); continue; }
                RECT r; GetWindowRect(Hwnd, out r);
                int w = r.R - r.L, h = r.B - r.T;
                if (w < 80 || h < 80) { Thread.Sleep(300); continue; }
                if (w != bw || h != bh) {
                    if (memDC != IntPtr.Zero) { SelectObject(memDC, old); DeleteObject(dib); DeleteDC(memDC); }
                    memDC = CreateCompatibleDC(IntPtr.Zero);
                    var bi = new BMIH { size = 40, w = w, h = -h, planes = 1, bpp = 32 };
                    dib = CreateDIBSection(memDC, ref bi, 0, out bits, IntPtr.Zero, 0);
                    old = SelectObject(memDC, dib);
                    bw = w; bh = h; frame = new int[w * h]; heat = null; haveRect = false;
                }
                tick++;
                if (haveRect && tick % 60 != 0 && OnScreen(r)) {
                    // fast: copy only the video rectangle straight from the screen
                    if (smallDC == IntPtr.Zero || sw != rw || sh != rh) {
                        if (smallDC != IntPtr.Zero) { SelectObject(smallDC, sold); DeleteObject(sdib); DeleteDC(smallDC); }
                        smallDC = CreateCompatibleDC(IntPtr.Zero);
                        var sbi = new BMIH { size = 40, w = rw, h = -rh, planes = 1, bpp = 32 };
                        sdib = CreateDIBSection(smallDC, ref sbi, 0, out sbits, IntPtr.Zero, 0);
                        sold = SelectObject(smallDC, sdib); sw = rw; sh = rh; small = new int[rw * rh];
                    }
                    IntPtr scr = GetDC(IntPtr.Zero);
                    BitBlt(smallDC, 0, 0, rw, rh, scr, r.L + rx, r.T + ry, 0x00CC0020);
                    ReleaseDC(IntPtr.Zero, scr);
                    Marshal.Copy(sbits, small, 0, rw * rh);
                    double l2 = Scale(small, rw, rh, 0, 0, rw, rh);
                    Status = "";
                    int ms2 = (int)(DateTime.Now - t0).TotalMilliseconds;
                    Thread.Sleep(Math.Max(1, 16 - ms2));   // ~60 fps
                    continue;
                }
                if (!PrintWindow(Hwnd, memDC, 2)) { Status = "Couldn't read the browser window"; Thread.Sleep(300); continue; }
                Marshal.Copy(bits, frame, 0, w * h);
                Detect(w, h);
                if (haveRect) {
                    double lum = Scale(frame, w, h, rx, ry, rw, rh);
                    if (lum < 3) blackRun++; else blackRun = 0;
                    Status = blackRun > 45 ? "The video shows up black.\nTurn off hardware acceleration in your browser's settings" : "";
                } else Status = "Finding the video…";
                int ms = (int)(DateTime.Now - t0).TotalMilliseconds;
                Thread.Sleep(Math.Max(5, 45 - ms));
            } catch (Exception e) { Status = "Video error: " + e.Message; Thread.Sleep(500); }
        }
    }

    // motion map: the video is the big area that keeps changing
    static void Detect(int w, int h) {
        int nw = w / CELL, nh = h / CELL;
        if (heat == null || nw != gw || nh != gh) { gw = nw; gh = nh; heat = new float[gw * gh]; prev = new int[gw * gh]; seen = 0; }
        for (int gy = 0; gy < gh; gy++) {
            int row = (gy * CELL + CELL / 2) * w;
            for (int gx = 0; gx < gw; gx++) {
                int i = gy * gw + gx;
                int p = frame[row + gx * CELL + CELL / 2], q = prev[i];
                int d = Math.Abs((p & 255) - (q & 255)) + Math.Abs(((p >> 8) & 255) - ((q >> 8) & 255)) + Math.Abs(((p >> 16) & 255) - ((q >> 16) & 255));
                heat[i] = heat[i] * 0.97f + (d > 24 ? 1f : 0f);
                prev[i] = p;
            }
        }
        seen++;
        if (seen % 8 == 0 && seen > 8) ComputeRect(w, h);
    }

    static void ComputeRect(int w, int h) {
        bool[] m = new bool[gw * gh]; int cnt = 0;
        for (int i = 0; i < m.Length; i++) if (heat[i] > 1.2f) { m[i] = true; cnt++; }
        if (cnt < 24) return;
        // biggest connected moving area
        int[] lab = new int[m.Length]; int best = 0, bestN = 0, bx0 = 0, by0 = 0, bx1 = 0, by1 = 0, label = 0;
        var stack = new System.Collections.Generic.Stack<int>();
        for (int s = 0; s < m.Length; s++) {
            if (!m[s] || lab[s] != 0) continue;
            label++; int n = 0, x0 = int.MaxValue, y0 = int.MaxValue, x1 = 0, y1 = 0;
            stack.Push(s); lab[s] = label;
            while (stack.Count > 0) {
                int c = stack.Pop(); n++; int cx = c % gw, cy = c / gw;
                if (cx < x0) x0 = cx; if (cy < y0) y0 = cy; if (cx > x1) x1 = cx; if (cy > y1) y1 = cy;
                for (int dy = -2; dy <= 2; dy++) for (int dx = -2; dx <= 2; dx++) {
                    int nx = cx + dx, ny = cy + dy; if (nx < 0 || ny < 0 || nx >= gw || ny >= gh) continue;
                    int k = ny * gw + nx; if (m[k] && lab[k] == 0) { lab[k] = label; stack.Push(k); }
                }
            }
            if (n > bestN) { bestN = n; best = label; bx0 = x0; by0 = y0; bx1 = x1; by1 = y1; }
        }
        if (bestN < 24) return;
        double X = bx0 * CELL, Y = by0 * CELL, W = (bx1 - bx0 + 1) * CELL, H = (by1 - by0 + 1) * CELL;
        if (W * H < w * h * 0.03) return;
        // fit to 16:9 around the moving area
        double ar = 16.0 / 9.0;
        if (W / H > ar) { double nh2 = W / ar; Y -= (nh2 - H) / 2; H = nh2; } else { double nw2 = H * ar; X -= (nw2 - W) / 2; W = nw2; }
        if (W > w) { W = w; } if (H > h) { H = h; }
        X = Math.Max(0, Math.Min(X, w - W)); Y = Math.Max(0, Math.Min(Y, h - H));
        if (haveRect) {
            double ix = Math.Max(0, Math.Min(rx + rw, X + W) - Math.Max(rx, X)), iy = Math.Max(0, Math.Min(ry + rh, Y + H) - Math.Max(ry, Y));
            double inter = ix * iy, uni = rw * rh + W * H - inter;
            if (inter / uni > 0.82) return;   // close enough: keep the picture steady
        }
        rx = (int)X; ry = (int)Y; rw = (int)W; rh = (int)H; haveRect = true;
    }

    static double Scale(int[] src, int w, int h, int X, int Y, int W, int H) {
        double sum = 0;
        for (int oy = 0; oy < OH; oy++) {
            double fy = Y + (oy + 0.5) * H / OH;
            int y0 = Math.Min(h - 1, (int)fy), y1 = Math.Min(h - 1, y0 + 1);
            for (int ox = 0; ox < OW; ox++) {
                double fx = X + (ox + 0.5) * W / OW;
                int x0 = Math.Min(w - 1, (int)fx), x1 = Math.Min(w - 1, x0 + 1);
                int a = src[y0 * w + x0], b = src[y0 * w + x1], c = src[y1 * w + x0], d = src[y1 * w + x1];
                int B = ((a & 255) + (b & 255) + (c & 255) + (d & 255)) >> 2;
                int G = (((a >> 8) & 255) + ((b >> 8) & 255) + ((c >> 8) & 255) + ((d >> 8) & 255)) >> 2;
                int R = (((a >> 16) & 255) + ((b >> 16) & 255) + ((c >> 16) & 255) + ((d >> 16) & 255)) >> 2;
                int o = (oy * OW + ox) * 4;
                work[o] = (byte)B; work[o + 1] = (byte)G; work[o + 2] = (byte)R; work[o + 3] = 255;
                if ((ox & 15) == 0) sum += R + G + B;
            }
        }
        double lum = sum / (OH * (OW / 16) * 3.0);
        // a sudden all-black frame is the browser handing back a blank capture: keep the last good picture
        if (lum < 3 && lastLum > 10 && blackHold < 90) { blackHold++; return lum; }
        blackHold = 0; lastLum = lum;
        lock (gate) { Buffer.BlockCopy(work, 0, outBuf, 0, work.Length); Fresh = true; }
        return lum;
    }
}
'@
    [UmMirror]::Start()
    $VideoOk = $true
} catch { Write-Log 'video' ($_ | Out-String) }

# ------------------------------------------------------------------ lyrics (LRCLIB, follows the song)
$Ly = @{ Sync = $null; Handled = $true; Times = $null; Texts = @(); Current = -1; Shown = ''; Msg = $false; FloatText = ''; Flip = $false }

function Clean-Title([string]$t) {
    $t = [regex]::Replace($t, '\s*[\(\[][^\)\]]*(feat\.|ft\.|remaster|live|version|edit|mix|official|video|audio|lyrics)[^\)\]]*[\)\]]', '', 'IgnoreCase')
    $t = [regex]::Replace($t, '\s+-\s+.*(remaster|version|live|edit|mix).*$', '', 'IgnoreCase')
    return $t.Trim()
}

function Clear-Lyrics {
    $Ly.Times = $null; $Ly.Texts = @(); $Ly.Current = -1; $Ly.Handled = $true
    Set-LyricText ''
}

function Start-Lyrics {
    Clear-Lyrics
    if (-not $M.Title) { return }
    $artist = $M.Artist; $title = Clean-Title $M.Title
    if (-not $artist -and $title -match '^(.+?)\s+-\s+(.+)$') { $artist = $Matches[1]; $title = $Matches[2] }   # e.g. YouTube titles
    $Ly.Sync = [hashtable]::Synchronized(@{ Done = $false; Result = $null; Error = $null })
    $Ly.Handled = $false
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($artist, $title, $dur, $sync)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $h = @{ 'User-Agent' = 'Unmusique/1.0 (Windows music widget)' }
            $base = 'https://lrclib.net/api/'
            function Norm([string]$x) { return ([regex]::Replace($x.ToLowerInvariant(), '[^\p{L}\p{N}]+', '')) }
            $want = Norm $title
            # the first artist only ("A, B & C" / "A feat. B" -> A), for matching
            $wantArt = Norm (([regex]::Split([string]$artist, '\s*(,|&|;|\bfeat\.?|\bft\.?|\bx\b|\band\b)\s*', 'IgnoreCase'))[0])
            # how well a lyrics entry matches the song that's playing (higher = better, below 4 = not this song)
            function Score($c) {
                if (-not $c -or -not ($c.syncedLyrics -or $c.plainLyrics)) { return -99 }
                $ct = Norm ([string]$c.trackName); $ca = Norm ([string]$c.artistName)
                $sc = 0.0
                if ($ct -eq $want) { $sc += 3 } elseif ($want -and $ct -and ($ct.Contains($want) -or $want.Contains($ct))) { $sc += 1.5 } else { return -99 }
                if ($wantArt) {
                    if ($ca -eq $wantArt) { $sc += 3 } elseif ($ca -and ($ca.Contains($wantArt) -or $wantArt.Contains($ca))) { $sc += 2 } else { return -99 }
                }
                if ($dur -gt 0 -and $c.duration) {
                    $dd = [Math]::Abs([double]$c.duration - $dur)
                    if ($dd -le 2) { $sc += 3 } elseif ($dd -le 5) { $sc += 1.5 } elseif ($dd -gt 15) { return -99 } else { $sc -= 1 }
                }
                if ($c.syncedLyrics) { $sc += 2 }
                return $sc
            }
            $r = $null; $rs = -1.0
            $tries = @()
            if ($artist -and $title) {
                $q = 'artist_name=' + [Uri]::EscapeDataString($artist) + '&track_name=' + [Uri]::EscapeDataString($title)
                if ($dur -gt 0) { $tries += @{ Url = $base + 'get?' + $q + '&duration=' + [int][Math]::Round($dur); One = $true } }
                $tries += @{ Url = $base + 'search?' + $q; One = $false }
                $tries += @{ Url = $base + 'search?q=' + [Uri]::EscapeDataString($artist + ' ' + $title); One = $false }
            }
            if (-not $artist) { $tries += @{ Url = $base + 'search?track_name=' + [Uri]::EscapeDataString($title); One = $false } }
            foreach ($t in $tries) {
                try {
                    # read as UTF-8 always (Windows PowerShell guesses Latin-1 when the server doesn't say, which turned
                    # Japanese, Korean, Chinese and accented lyrics into garbage like "æ°ä»")
                    $wc0 = New-Object Net.WebClient; $wc0.Encoding = [Text.Encoding]::UTF8; $wc0.Headers['User-Agent'] = $h['User-Agent']
                    $resp = $wc0.DownloadString($t.Url) | ConvertFrom-Json
                    foreach ($cand in @($resp)) {
                        $cs = Score $cand
                        if ($cs -gt $rs) { $rs = $cs; $r = $cand }
                    }
                    # a timed, same-length, same-artist match is as good as it gets
                    if ($r -and $rs -ge 10) { break }
                } catch {}
            }
            if ($rs -lt 4) { $r = $null }
            if ($r) { $sync.Result = @{ Synced = [string]$r.syncedLyrics; Plain = [string]$r.plainLyrics } }
        } catch { $sync.Error = $_.Exception.Message }
        $sync.Done = $true
    }).AddArgument($artist).AddArgument($title).AddArgument($M.Dur).AddArgument($Ly.Sync)
    [void]$ps.BeginInvoke()
}

function Check-Lyrics {
    if (-not $Ly.Sync -or $Ly.Handled -or -not $Ly.Sync.Done) { return }
    $Ly.Handled = $true
    $res = $Ly.Sync.Result
    if ($Ly.Sync.Error -and -not $res) { Show-LyricNote "Couldn't reach the lyrics service"; return }
    if (-not $res -or -not $res.Synced) { Show-LyricNote 'No lyrics found for this song'; return }   # only timed lyrics can follow along
    $times = @(); $texts = @()
    foreach ($ln in ($res.Synced -split "`n")) {
        if ($ln -match '^\[(\d+):(\d+(?:\.\d+)?)\](.*)$') {
            $times += ([int]$Matches[1] * 60 + [double]::Parse($Matches[2], $inv)); $texts += $Matches[3].Trim()
        }
    }
    if ($times.Count -gt 0) { $Ly.Times = [double[]]$times; $Ly.Texts = $texts; $Ly.Current = -2 }
}

# the lyric colour from Settings: white, the album cover's colour (follows each song, gliding with it), or a fixed colour
function Lyric-Colour {
    $lc0 = '#F4F4F8'
    if ($S.LyricColor -eq 'album') { if ($M.AlbumHex) { $lc0 = (Get-Vivid (Col $M.AlbumHex)).ToString() } }
    elseif ($S.LyricColor -match '^#[0-9A-Fa-f]{6}$') { $lc0 = $S.LyricColor }
    # Lyric opacity (Settings > Lyrics) is the colour's own see-through-ness, so fades and animations stay as they are
    $cc0 = Col $lc0
    $al = [int][Math]::Round(255 * [Math]::Max(0.1, [Math]::Min(1.0, [double]$S.LyricOpacity)))
    return ('#{0:X2}{1:X2}{2:X2}{3:X2}' -f $al, $cc0.R, $cc0.G, $cc0.B)
}
function Resize-Lyrics {
    $f = [double]$S.LyricSize
    $UI.CardLyric.FontSize = 13 * $f; $UI.CardLyric.Height = [Math]::Ceiling(19 * $f)
    foreach ($tb in $UI.FloatA, $UI.FloatB) { $tb.FontSize = 15.5 * $f }
    if ($OrbUI) { foreach ($tb in $OrbUI.OrbLyA, $OrbUI.OrbLyB) { if ($tb) { $tb.FontSize = 15.5 * $f } } }
    if ($OrbUI -and $OrbWin.IsVisible) { try { Set-OrbPos $OrbL.Pos } catch {} }
}
function Recolour-Lyrics {
    if ($Ly.Msg) { return }
    $lc = Brush (Lyric-Colour)
    foreach ($tb in $UI.FloatA, $UI.FloatB, $UI.CardLyric) { $tb.Foreground = $lc }
    if ($OrbUI) { foreach ($tb in $OrbUI.OrbLyA, $OrbUI.OrbLyB) { if ($tb) { $tb.Foreground = $lc } } }
}
function Set-LyricText([string]$text, [switch]$Message) {
    $Ly.Msg = [bool]$Message
    if ($text -eq $Ly.Shown) { return }
    $Ly.Shown = $text
    $UI.CardLyric.Text = $text
    $UI.CardLyric.Foreground = Brush $(if ($Message) { '#8E8B99' } else { (Lyric-Colour) })
    Keys $UI.CardLyric $OP @(@(0, 0), @(460, 1, 'Soft'))
    Keys $UI.CardLyricY $TY @(@(0, 8), @(520, 0, 'Out'))
    Update-FloatLyric
}

# the line under the pill: the new one rises in while the old one drifts up and fades out
function Update-FloatLyric([switch]$Force) {
    Update-OrbLyric $Force
    $show = ($S.Lyrics -and $S.PillLyric -and -not $S.Expanded -and $Ly.Shown)
    if (-not $show) { Anim $UI.FloatLyric $OP 0 260 0 'Soft'; $Ly.FloatText = ''; return }
    Anim $UI.FloatLyric $OP 1 260 0 'Soft'
    if ($Ly.FloatText -eq $Ly.Shown -and -not $Force) { return }
    $Ly.FloatText = $Ly.Shown
    if ($Ly.Flip) { $incoming = $UI.FloatA; $inY = $UI.FloatAY; $outgoing = $UI.FloatB; $outY = $UI.FloatBY }
    else          { $incoming = $UI.FloatB; $inY = $UI.FloatBY; $outgoing = $UI.FloatA; $outY = $UI.FloatAY }
    $Ly.Flip = -not $Ly.Flip
    $incoming.Text = $Ly.Shown
    $incoming.Foreground = Brush $(if ($Ly.Msg) { '#B9B6C4' } else { (Lyric-Colour) })
    $incoming.FontSize = $(if ($Ly.Msg) { 13 } else { 15.5 * [double]$S.LyricSize })
    Keys $incoming $OP @(@(0, 0), @(120, 0, 'Linear'), @(600, 1, 'Soft'))
    Keys $inY $TY @(@(0, 16), @(120, 16, 'Linear'), @(700, 0, 'Out'))
    Keys $outgoing $OP @(@(0, $outgoing.Opacity), @(380, 0, 'Soft'))
    Keys $outY $TY @(@(0, $outY.Y), @(480, -14, 'Out'))
}

# 'No lyrics' notes fade away by themselves
$lyMsgTimer = New-Object Windows.Threading.DispatcherTimer
$lyMsgTimer.Interval = [TimeSpan]::FromMilliseconds(3600)
$lyMsgTimer.Add_Tick({ $lyMsgTimer.Stop(); if ($Ly.Msg) { Set-LyricText '' } })
function Show-LyricNote([string]$msg) {
    if (-not $S.Lyrics) { return }
    Set-LyricText $msg -Message
    $lyMsgTimer.Stop(); $lyMsgTimer.Start()
}

function Tick-Lyrics([double]$Ahead = 0) {
    Check-Lyrics
    if (-not $S.Lyrics -or -not $Ly.Times) { if ($Ly.Shown -and -not $Ly.Msg) { Set-LyricText '' }; return }
    $pos = (Get-Pos) + 0.25 + $Ahead
    $idx = -1
    for ($i = 0; $i -lt $Ly.Times.Count; $i++) { if ($Ly.Times[$i] -le $pos) { $idx = $i } else { break } }
    if ($idx -eq $Ly.Current) { return }
    # a line shown a moment early (while Settings was building) stays up rather than flicking back
    if ($idx -eq $Ly.Current - 1 -and $Ly.EarlyUntil -and [DateTime]::Now -lt $Ly.EarlyUntil) { return }
    $Ly.Current = $idx
    $text = if ($idx -ge 0) { [string]$Ly.Texts[$idx] } else { '' }
    if (-not $text -and $idx -ge 0) { $text = [string][char]0x266A }
    Set-LyricText $text
}

function Update-LyricsBtn {
    $UI.LyricsBtn.Background = Brush $(if ($S.Lyrics) { (Acc 'CC') } else { '#1FFFFFFF' })
}
function Fix-ChromeShortcuts {
    $mark = Join-Path $DataDir 'browser-fix3.done'
    if (Test-Path $mark) { return }
    $locked = @()
    $flags = '--disable-features=CalculateNativeWinOcclusion --disable-backgrounding-occluded-windows'
    $places = @(
        (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'),
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
        [Environment]::GetFolderPath('Desktop'), (Join-Path $env:PUBLIC 'Desktop'))
    $log = @()
    try {
        $sh = New-Object -ComObject WScript.Shell
        foreach ($dir in $places) {
            if (-not (Test-Path $dir)) { continue }
            foreach ($lnk in Get-ChildItem -Path $dir -Filter '*.lnk' -ErrorAction SilentlyContinue) {
                try {
                    $sc = $sh.CreateShortcut($lnk.FullName)
                    if ($sc.TargetPath -notmatch '\\(chrome|msedge|brave|vivaldi|opera|launcher|chromium|thorium|browser|arc|whale|epic)\.exe$') { continue }
                    if ($sc.TargetPath -match '\\launcher\.exe$' -and $sc.TargetPath -notmatch 'Opera') { continue }
                    if ($sc.Arguments -match 'CalculateNativeWinOcclusion') { $log += "already: $($lnk.FullName)"; continue }
                    $sc.Arguments = ($sc.Arguments + ' ' + $flags).Trim()
                    $sc.Save(); $log += "updated: $($lnk.FullName)"
                } catch { $locked += $lnk.FullName; $log += "needs admin: $($lnk.FullName)" }
            }
        }
    } catch { $log += "error: $($_.Exception.Message)" }
    # Firefox and its relatives: switch off their own "stop drawing when covered" setting in each profile
    foreach ($root in @((Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'), (Join-Path $env:APPDATA 'librewolf\Profiles'),
                        (Join-Path $env:APPDATA 'Waterfox\Profiles'), (Join-Path $env:APPDATA 'Floorp\Profiles'), (Join-Path $env:APPDATA 'zen\Profiles'))) {
        if (-not (Test-Path $root)) { continue }
        foreach ($prof in Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue) {
            try {
                $uj = Join-Path $prof.FullName 'user.js'
                $line = 'user_pref("widget.windows.window_occlusion_tracking.enabled", false);'
                $cur = if (Test-Path $uj) { Get-Content -Path $uj -Raw } else { '' }
                if ($cur -notmatch 'window_occlusion_tracking') { Add-Content -Path $uj -Value $line; $log += "firefox: $($prof.FullName)" }
            } catch { $log += "firefox skipped: $($prof.FullName)" }
        }
    }
    # shortcuts shared by everyone on the PC (Start menu) need Windows' permission: one prompt
    if ($locked.Count -gt 0) {
        $list = ($locked | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ','
        $cmd = "`$f='$flags'; `$sh=New-Object -ComObject WScript.Shell; foreach(`$p in @($list)){ `$lk=`$sh.CreateShortcut(`$p); if(`$lk.Arguments -notmatch 'CalculateNativeWinOcclusion'){ `$lk.Arguments=(`$lk.Arguments+' '+`$f).Trim(); `$lk.Save() } }"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        try {
            $pr = Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -WindowStyle Hidden -EncodedCommand $enc" -Verb RunAs -WindowStyle Hidden -PassThru
            $pr.WaitForExit(15000) | Out-Null
            $log += "admin update ran (exit $($pr.ExitCode))"
        } catch { $log += "admin update declined: $($_.Exception.Message)" }
    }
    try { Set-Content -Path $mark -Value ($log -join "`r`n") } catch {}
}
# first time someone turns on live video: one quick yes/no, then it's set up for good
function Ensure-ChromeFix {
    $mark = Join-Path $DataDir 'browser-fix3.done'; $no = Join-Path $DataDir 'chrome-fix.declined'
    if ((Test-Path $mark) -or (Test-Path $no)) { return }
    $msg = "To keep the YouTube video live in Unmusique while Chrome is covered or hidden, Unmusique can add a small startup option to your browser shortcuts (taskbar, Start menu, desktop) and switch off Firefox's matching setting.`r`n`r`nIt only stops Chrome from pausing its drawing when it's out of sight. Close and reopen your browser afterwards for it to apply.`r`n`r`nTurn it on?"
    $r = [Windows.MessageBox]::Show($window, $msg, 'Unmusique - live video', 'YesNo', 'Question')
    if ($r -eq 'Yes') { Fix-ChromeShortcuts } else { try { Set-Content -Path $no -Value 'declined' } catch {} }
}

$VidBmp = New-Object Windows.Media.Imaging.WriteableBitmap 640, 360, 96, 96, ([Windows.Media.PixelFormats]::Bgra32), $null
$UI.VideoImg.Source = $VidBmp
$VideoOn = $false; $PopOpen = $false; $PopWin = $null; $PopUI = @{}
$vidTimer = New-Object Windows.Threading.DispatcherTimer
$vidTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$vidPump = { if ($VideoOk -and ($VideoOn -or $PopOpen) -and [UmMirror]::Fresh) { [UmMirror]::CopyTo($VidBmp) } }
$VidPumpOn = $false
$vidTimer.Add_Tick({
    if (-not $VideoOk) { return }
    [UmMirror]::Enabled = (($VideoOn -and $UI.CardLayer.Opacity -gt 0.05) -or $PopOpen)
    $needPump = [bool]([UmMirror]::Enabled)
    if ($needPump -and -not $VidPumpOn) { [Windows.Media.CompositionTarget]::add_Rendering($vidPump); $script:VidPumpOn = $true }
    elseif (-not $needPump -and $VidPumpOn) { [Windows.Media.CompositionTarget]::remove_Rendering($vidPump); $script:VidPumpOn = $false }
    try { Update-WvPlayer } catch { $Wv.Failed = $true; Write-VideoLog ('player error: ' + $_.Exception.Message) }
    $msg = [UmMirror]::Status
    if ($UI.VideoStatus.Text -ne $msg) { $UI.VideoStatus.Text = $msg }
    $UI.VideoImg.Opacity = $(if ($msg) { 0.25 } else { 1 })
    if ($PopOpen) {
        if ($PopUI.Status.Text -ne $msg) { $PopUI.Status.Text = $msg }
        $PopUI.Img.Opacity = $(if ($msg) { 0.25 } else { 1 })
    }
})

# in video mode the buttons + shading fade away until you hover the card
function Set-ArtChrome([bool]$show) {
    $to = $(if ($show) { 1 } else { 0 })
    foreach ($el in $UI.ArtButtons, $UI.SourceRow, $UI.ArtShade, $UI.VideoTools) { Anim $el $OP $to 260 0 'Soft' }
}
$UI.ArtBox.Add_MouseEnter({ if ($VideoOn) { Set-ArtChrome $true } })
$UI.ArtBox.Add_MouseLeave({ if ($VideoOn) { Set-ArtChrome $false } })

function Set-VideoMode([bool]$on) {
    $script:VideoOn = $on
    if (-not $VideoOk) { $UI.VideoStatus.Text = "Live video couldn't start on this PC" }
    if ($on) {
        $UI.VideoLayer.Visibility = 'Visible'; Anim $UI.VideoLayer $OP 1 320 0 'Soft'
        Anim $UI.Viz $OP 0 240 0 'Soft'
        $UI.PopOutBtn.Visibility = 'Visible'; $UI.HideBrowserBtn.Visibility = 'Visible'
        try { Ensure-ChromeFix } catch {}
        try { Start-WebView2Fetch } catch {}
        $vidTimer.Start()
        $UI.VideoBtn.Foreground = Brush (Acc)
        if (-not $UI.ArtBox.IsMouseOver) { Set-ArtChrome $false }
    } else {
        Anim $UI.VideoLayer $OP 0 260 0 'Soft'; Anim $UI.Viz $OP 1 320 0 'Soft'
        $UI.PopOutBtn.Visibility = 'Collapsed'; $UI.HideBrowserBtn.Visibility = 'Collapsed'
        if (-not $PopOpen) { $vidTimer.Stop(); if ($VideoOk) { [UmMirror]::Enabled = $false; [UmMirror]::PlayerMode = $false }; Set-BrowserMuted $false; if ($Wv.Ctl) { $Wv.Ctl.Visibility = 'Collapsed'; try { [void]$Wv.Ctl.CoreWebView2.ExecuteScriptAsync("var v=document.querySelector('video');if(v)v.pause();") } catch {} } }
        $UI.VideoBtn.ClearValue([Windows.Controls.Control]::ForegroundProperty)
        Set-ArtChrome $true
        $vidHide = New-Object Windows.Threading.DispatcherTimer; $vidHide.Interval = [TimeSpan]::FromMilliseconds(280)
        $vidHide.Add_Tick({ param($src, $e) $src.Stop(); if (-not $VideoOn) { $UI.VideoLayer.Visibility = 'Collapsed' } }); $vidHide.Start()
    }
}

# ---- Unmusique's own player: plays the same YouTube video (muted, kept in sync with the browser),
#      so it stays smooth even when the browser is covered or minimized. Uses Microsoft's WebView2 (Edge engine).
$WvDir = Join-Path $DataDir 'webview2'
$Wv = @{ Ready = $false; Failed = $false; Ctl = $null; Id = ''; Fetch = $null; Tick = 0; Started = $false; MutedProc = ''; LastVol = -1; AdOn = $false; SyncTask = $null }
$WvCss = @'
(function(){
  if (window.__umVideoOnly) { var st=document.getElementById("um-style"); if (st) return; }
  window.__umVideoOnly = true;
  var css = "html,body,ytd-app{background:#000!important;overflow:hidden!important}" +
    "#masthead-container,ytd-masthead,#secondary,#below,#related,ytd-comments,tp-yt-app-drawer,ytd-mini-guide-renderer,ytd-popup-container," +
    "tp-yt-iron-overlay-backdrop,.ytp-chrome-bottom,.ytp-chrome-top,.ytp-gradient-top,.ytp-gradient-bottom,.ytp-pause-overlay," +
    ".ytp-ce-element,.ytp-cards-teaser,.ytp-paid-content-overlay,.ytp-watermark,.iv-branding,.ytp-spinner," +
    ".ytp-caption-window-container,.caption-window,.ytp-caption-segment{display:none!important}" +
    "video.html5-main-video{position:fixed!important;left:0!important;top:0!important;width:100vw!important;height:100vh!important;" +
    "object-fit:contain!important;z-index:2147483646!important;background:#000!important}";
  function add(){ if (document.getElementById("um-style")) return; var s=document.createElement("style"); s.id="um-style"; s.textContent=css;
    (document.head||document.documentElement).appendChild(s); }
  add(); document.addEventListener("DOMContentLoaded", add);
  if (!window.__umTimer) window.__umTimer = setInterval(add, 800);
})();
'@
function Write-VideoLog([string]$logText) { Write-Log 'video' $logText }
function Start-WebView2Fetch {
    if ($Wv.Started) { return }
    $Wv.Started = $true
    $core = Join-Path $WvDir 'Microsoft.Web.WebView2.Core.dll'
    if ((Test-Path $core) -and (Test-Path (Join-Path $WvDir 'Microsoft.Web.WebView2.Wpf.dll')) -and (Test-Path (Join-Path $WvDir 'WebView2Loader.dll'))) {
        $Wv.Fetch = [hashtable]::Synchronized(@{ Done = $true; Ok = $true; Error = '' }); return
    }
    $Wv.Fetch = [hashtable]::Synchronized(@{ Done = $false; Ok = $false; Error = '' })
    $wps = [powershell]::Create()
    [void]$wps.AddScript({
        param($dir, $fsync)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $wc = New-Object Net.WebClient; $wc.Headers['User-Agent'] = 'Unmusique'
            $idx = $wc.DownloadString('https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/index.json') | ConvertFrom-Json
            $ver = @($idx.versions | Where-Object { $_ -notmatch '-' })[-1]
            $tmp = Join-Path $env:TEMP ('unmusique-webview2-' + $ver + '.zip')
            $wc.DownloadFile('https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/' + $ver + '/microsoft.web.webview2.' + $ver + '.nupkg', $tmp)
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $arch = if ([Environment]::Is64BitProcess) { 'win-x64' } else { 'win-x86' }
            $zip = [IO.Compression.ZipFile]::OpenRead($tmp)
            $libs = @($zip.Entries | Where-Object { $_.FullName -match '^lib/net4\d+/Microsoft\.Web\.WebView2\.(Core|Wpf)\.dll$' } | Sort-Object FullName -Descending)
            foreach ($name in 'Microsoft.Web.WebView2.Core.dll', 'Microsoft.Web.WebView2.Wpf.dll') {
                $ent = $libs | Where-Object { $_.Name -eq $name } | Select-Object -First 1
                if ($ent) { [IO.Compression.ZipFileExtensions]::ExtractToFile($ent, (Join-Path $dir $name), $true) }
            }
            $ld = $zip.Entries | Where-Object { $_.FullName -eq ('runtimes/' + $arch + '/native/WebView2Loader.dll') } | Select-Object -First 1
            if ($ld) { [IO.Compression.ZipFileExtensions]::ExtractToFile($ld, (Join-Path $dir 'WebView2Loader.dll'), $true) }
            $zip.Dispose()
            $fsync.Ok = $true
        } catch { $fsync.Error = $_.Exception.Message }
        $fsync.Done = $true
    }).AddArgument($WvDir).AddArgument($Wv.Fetch)
    [void]$wps.BeginInvoke()
}
function Load-WebView2 {
    try {
        Add-Type -Path (Join-Path $WvDir 'Microsoft.Web.WebView2.Core.dll')
        Add-Type -Path (Join-Path $WvDir 'Microsoft.Web.WebView2.Wpf.dll')
        try { [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::SetLoaderDllFolderPath($WvDir) } catch {}
        if (-not ('Microsoft.Web.WebView2.Wpf.WebView2CompositionControl' -as [type])) { Write-VideoLog 'WebView2 composition control missing'; return $false }
        return $true
    } catch { Write-VideoLog ('WebView2 load failed: ' + $_.Exception.Message); return $false }
}
function New-WvPlayer {
    try {
        $c = New-Object Microsoft.Web.WebView2.Wpf.WebView2CompositionControl
        $cprops = New-Object Microsoft.Web.WebView2.Wpf.CoreWebView2CreationProperties
        $cprops.UserDataFolder = Join-Path $DataDir 'webview2-data'
        $c.CreationProperties = $cprops
        $c.IsHitTestVisible = $false
        $c.Add_CoreWebView2InitializationCompleted({ param($src, $e)
            if (-not $e.IsSuccess) { $Wv.Failed = $true; Write-VideoLog ('WebView2 start failed: ' + $e.InitializationException); return }
            $cw = $src.CoreWebView2
            $cw.IsMuted = $false
            $cw.Settings.AreDefaultContextMenusEnabled = $false
            $cw.Settings.IsStatusBarEnabled = $false
            [void]$cw.AddScriptToExecuteOnDocumentCreatedAsync($WvCss)
            $cw.add_DOMContentLoaded({ param($s2, $e2) try { [void]$s2.ExecuteScriptAsync($WvCss) } catch {} })
            $cw.add_NavigationCompleted({ param($s2, $e2) try { [void]$s2.ExecuteScriptAsync($WvCss) } catch {} })
            try { [void]$cw.ExecuteScriptAsync($WvCss) } catch {}
        })
        $Wv.Ctl = $c
    } catch { $Wv.Failed = $true; Write-VideoLog ('WebView2 player failed: ' + $_.Exception.Message) }
}
# The video always follows the BROWSER's media session, even while the widget is showing Spotify
# (music apps are shown first, so the shown session isn't necessarily the video).
function Get-VideoSession {
    if (-not $M.Mgr) { return $null }
    $want = ([string][UmMirror]::BrowserProc).ToLowerInvariant()
    $anyWeb = $null
    try {
        foreach ($cand in @($M.Mgr.GetSessions())) {
            if (-not $cand) { continue }
            $aid = ([string]$cand.SourceAppUserModelId).ToLowerInvariant()
            if ($aid -notmatch $BrowserIds) { continue }
            if ($want -and $aid.Contains($want)) { return $cand }
            if (-not $anyWeb) { $anyWeb = $cand }
        }
    } catch {}
    return $anyWeb
}
function Get-VideoState {
    $vs = Get-VideoSession
    if (-not $vs) { return @{ Sess = $null; Playing = [bool]$M.Playing; Pos = [double](Get-Pos) } }
    $vPlay = $false; $vPos = 0.0
    try { $vPlay = ($vs.GetPlaybackInfo().PlaybackStatus.ToString() -eq 'Playing') } catch {}
    try {
        $vtl = $vs.GetTimelineProperties(); $vPos = $vtl.Position.TotalSeconds
        $vAt = $vtl.LastUpdatedTime.LocalDateTime
        if ($vPlay -and $vAt.Year -ge 2000) { $vPos += ([DateTime]::Now - $vAt).TotalSeconds }
    } catch {}
    return @{ Sess = $vs; Playing = $vPlay; Pos = $vPos }
}
function Toggle-VideoPlay {
    $vs = Get-VideoSession
    if (-not $vs) { $UI.PlayBtn.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); return }
    try { [void]$vs.TryTogglePlayPauseAsync() } catch {}
    $pollSoon.Stop(); $pollSoon.Start()
}
function Sync-WvPlayer {
    if (-not $Wv.Ctl -or -not $Wv.Ctl.CoreWebView2) { return }
    $vst = Get-VideoState
    $pos = [Math]::Max([double]0, [double]$vst.Pos).ToString('0.00', $inv)
    $play = $(if ($vst.Playing) { 'true' } else { 'false' })
    # picture and sound come from this one player, so they're always in sync; it just follows the browser
    # (play/pause, seeks, next video). Small differences don't matter because the browser is muted.
    # During a YouTube ad this player leaves the timing alone, presses Skip as soon as YouTube offers it,
    # and lets you click the ad's own buttons. It returns 2 while an ad is showing.
    $skip = $(if ($S.SkipAds) { 'true' } else { 'false' })
    $js = "(function(t,play,skip){var v=document.querySelector('video');if(!v)return -1;v.muted=false;" +
          "var p=document.getElementById('movie_player');var ad=!!(p&&p.classList&&p.classList.contains('ad-showing'));" +
          "try{if(p&&p.unloadModule){p.unloadModule('captions');p.unloadModule('cc');}}catch(x){}" +
          "if(ad){var b=document.querySelector('.ytp-skip-ad-button,.ytp-ad-skip-button,.ytp-ad-skip-button-modern,.ytp-ad-skip-button-slot button,.ytp-ad-skip-button-container');" +
          "if(skip&&b&&b.offsetParent!==null){try{b.click();}catch(x){}}" +
          "if(play&&v.paused)v.play().catch(function(){});return 2;}" +
          "if(v.playbackRate!==1)v.playbackRate=1;" +
          "if(t>0&&Math.abs(t-v.currentTime)>2.5)v.currentTime=t;" +
          "if(play&&v.paused)v.play().catch(function(){});if(!play&&!v.paused)v.pause();return 1;})($pos,$play,$skip)"
    # what the last check found (ad or not) decides whether clicks go into the player
    if ($Wv.SyncTask -and $Wv.SyncTask.IsCompleted) {
        $adNow = $false; try { $adNow = ([string]$Wv.SyncTask.Result).Trim('"') -eq '2' } catch {}
        if ($adNow -ne [bool]$Wv.AdOn) { $Wv.AdOn = $adNow; $Wv.Ctl.IsHitTestVisible = $adNow; Write-VideoLog ('ad showing: ' + $adNow) }
    }
    try { [void]$Wv.Ctl.CoreWebView2.ExecuteScriptAsync($WvCss); $Wv.SyncTask = $Wv.Ctl.CoreWebView2.ExecuteScriptAsync($js) } catch {}
    # the browser's volume (and Unmusique's volume slider) carries over to this player
    if ($Wv.MutedProc) {
        $bv = [UmAudio]::GetVolume($Wv.MutedProc)
        if ($bv -ge 0 -and [Math]::Abs($bv - $Wv.LastVol) -gt 0.01) { $Wv.LastVol = $bv; [void][UmAudio]::SetAppVolumeAll('msedgewebview2', $bv) }
    }
}
# mute the browser while Unmusique's player is the one you hear; give its sound back afterwards
$MutedFile = Join-Path $DataDir 'muted-browser.txt'
function Set-BrowserMuted([bool]$on) {
    if ($on) {
        $bp = [UmMirror]::BrowserProc
        if (-not $bp -or $Wv.MutedProc -eq $bp) { return }
        if ($Wv.MutedProc) { [void][UmAudio]::SetAppMute($Wv.MutedProc, $false) }
        if ([UmAudio]::SetAppMute($bp, $true) -gt 0) { $Wv.MutedProc = $bp; $Wv.LastVol = -1; try { Set-Content -Path $MutedFile -Value $bp } catch {} }
    } elseif ($Wv.MutedProc) {
        [void][UmAudio]::SetAppMute($Wv.MutedProc, $false); $Wv.MutedProc = ''
        try { Remove-Item -Path $MutedFile -ErrorAction SilentlyContinue } catch {}
    }
}
# if Unmusique was closed unexpectedly while a browser was muted, unmute it now
try { if (Test-Path $MutedFile) { $mp = (Get-Content -Path $MutedFile -Raw).Trim(); if ($mp) { [void][UmAudio]::SetAppMute($mp, $false) }; Remove-Item $MutedFile -ErrorAction SilentlyContinue } } catch {}

# runs from the video timer: use the own player when it's ready and the browser shows a YouTube video
function Update-WvPlayer {
    if ($Wv.Failed) { [UmMirror]::PlayerMode = $false; Set-BrowserMuted $false; return }
    if (-not $Wv.Ready) {
        if ($Wv.Fetch -and $Wv.Fetch.Done) {
            if ($Wv.Fetch.Ok -and (Load-WebView2)) { $Wv.Ready = $true } else { $Wv.Failed = $true; if ($Wv.Fetch.Error) { Write-VideoLog ('WebView2 download failed: ' + $Wv.Fetch.Error) } }
        }
        return
    }
    $id = [UmMirror]::VideoId
    $want = ($VideoOn -or $PopOpen) -and $id
    if (-not $want) {
        [UmMirror]::PlayerMode = $false
        Set-BrowserMuted $false
        if ($Wv.Ctl -and $Wv.Ctl.Visibility -eq 'Visible') { $Wv.Ctl.Visibility = 'Collapsed'; try { [void]$Wv.Ctl.CoreWebView2.ExecuteScriptAsync("var v=document.querySelector('video');if(v)v.pause();") } catch {} }
        $UI.VideoImg.Visibility = 'Visible'
        return
    }
    if (-not $Wv.Ctl) { New-WvPlayer; if (-not $Wv.Ctl) { return } }
    # live in the pop-out when it's open, otherwise in the card
    $host2 = $(if ($PopOpen -and $PopUI.Inner) { $PopUI.Inner } else { $UI.VideoLayer })
    if ($Wv.Ctl.Parent -ne $host2) {
        if ($Wv.Ctl.Parent) { $Wv.Ctl.Parent.Children.Remove($Wv.Ctl) }
        [void]$host2.Children.Insert(0, $Wv.Ctl)
    }
    if ($Wv.Id -ne $id) {
        $Wv.Id = $id
        $start = [int][Math]::Max([double]0, [double](Get-VideoState).Pos)
        $Wv.Ctl.Source = New-Object Uri ('https://www.youtube.com/watch?v=' + $id + '&t=' + $start + 's')
    }
    $Wv.Ctl.Visibility = 'Visible'
    $UI.VideoImg.Visibility = 'Collapsed'
    if ($PopOpen) { $PopUI.Img.Visibility = 'Collapsed' }
    [UmMirror]::PlayerMode = $true
    Set-BrowserMuted $true
    $Wv.Tick++
    if ($Wv.Tick % 5 -eq 0) { Sync-WvPlayer }      # twice a second
}

# ---- pop-out player: its own floating, resizable window
$popXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Unmusique video" Width="512" Height="288" MinWidth="240" MinHeight="135" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="CanResizeWithGrip" Topmost="True" ShowInTaskbar="False">
  <Window.Resources>
    <!-- tooltips: dark rounded glass that fades and rises in, instead of the plain white box -->
    <Style TargetType="ToolTip">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Placement" Value="Top"/>
      <Setter Property="VerticalOffset" Value="-2"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border x:Name="tb" Margin="12" CornerRadius="10" Background="#F2141217" BorderBrush="#30FFFFFF" BorderThickness="1"
                  Padding="11,7" MaxWidth="270" Opacity="0" RenderTransformOrigin="0.5,1">
            <Border.RenderTransform><TransformGroup><ScaleTransform x:Name="ts" ScaleX="0.96" ScaleY="0.96"/><TranslateTransform x:Name="tt" Y="5"/></TransformGroup></Border.RenderTransform>
            <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.55" Color="#000000"/></Border.Effect>
            <ContentPresenter TextElement.Foreground="#ECECF2" TextElement.FontSize="11.5" TextElement.FontWeight="SemiBold">
              <ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsOpen" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="tb" Storyboard.TargetProperty="Opacity" From="0" To="1" Duration="0:0:0.16"/>
                <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="Y" From="5" To="0" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleX" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleY" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style x:Key="PopBtn" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Foreground" Value="#F4F4F8"/>
      <Setter Property="FontFamily" Value="Segoe Fluent Icons, Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Width="32" Height="32" CornerRadius="16" Background="#99101014" BorderBrush="#22FFFFFF" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#CC202028"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Frame" CornerRadius="14" Background="#000000" BorderBrush="#33FFFFFF" BorderThickness="1">
    <Grid x:Name="Inner">
      <Image x:Name="Img" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
      <TextBlock x:Name="Status" Foreground="#C9C6D4" FontSize="13" FontWeight="SemiBold" TextWrapping="Wrap" TextAlignment="Center"
                 HorizontalAlignment="Center" VerticalAlignment="Center" Margin="30,0" FontFamily="Segoe UI"/>
      <StackPanel x:Name="Btns" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,10,10,0" Opacity="0">
        <Button x:Name="Hide" Style="{StaticResource PopBtn}" Content="&#xE7B3;" Margin="0,0,6,0" ToolTip="Hide / bring back the browser"/>
        <Button x:Name="Play" Style="{StaticResource PopBtn}" Content="&#xE769;" Margin="0,0,6,0" ToolTip="Play / pause"/>
        <Button x:Name="Back" Style="{StaticResource PopBtn}" Content="&#xE944;" Margin="0,0,6,0" ToolTip="Put the video back in Unmusique"/>
        <Button x:Name="Close" Style="{StaticResource PopBtn}" Content="&#xE711;" ToolTip="Close the video player"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@
function Close-PopOut([bool]$backIn) {
    if (-not $PopWin) { return }
    $script:PopOpen = $false
    try { $PopWin.Close() } catch {}
    $script:PopWin = $null
    if ($backIn) { Set-VideoMode $true }
    elseif (-not $VideoOn) { $vidTimer.Stop(); if ($VideoOk) { [UmMirror]::Enabled = $false; [UmMirror]::PlayerMode = $false }; Set-BrowserMuted $false; if ($Wv.Ctl) { $Wv.Ctl.Visibility = 'Collapsed'; try { [void]$Wv.Ctl.CoreWebView2.ExecuteScriptAsync("var v=document.querySelector('video');if(v)v.pause();") } catch {} } }
}
function Open-PopOut {
    if ($PopWin) { $PopWin.Activate(); return }
    $pw = [Windows.Markup.XamlReader]::Parse($popXaml)
    foreach ($n in 'Frame','Inner','Img','Status','Btns','Hide','Play','Back','Close') { $PopUI[$n] = $pw.FindName($n) }
    $PopUI.Img.Source = $VidBmp
    # place it beside the widget
    $pw.Left = [Math]::Max([double]0, $window.Left - 530); $pw.Top = $window.Top + 20
    $pw.Add_SizeChanged({ param($src, $e)
        # keep the 16:9 shape whichever edge you drag
        if ($e.WidthChanged) { $hh = [Math]::Round($src.ActualWidth * 9 / 16); if ([Math]::Abs($src.Height - $hh) -gt 1) { $src.Height = $hh } }
        $PopUI.Inner.Clip = New-Object Windows.Media.RectangleGeometry ((New-Object Windows.Rect 0, 0, ([Math]::Max([double]0, $src.ActualWidth - 2)), ([Math]::Max([double]0, $src.ActualHeight - 2)))), 13, 13
    })
    $pw.Add_MouseWheel({ param($src, $e)
        # scroll to resize
        $nw = [Math]::Max([double]240, [Math]::Min([double]1600, $src.Width * $(if ($e.Delta -gt 0) { 1.08 } else { 0.926 })))
        $src.Width = $nw; $src.Height = [Math]::Round($nw * 9 / 16)
    })
    $pw.Add_MouseLeftButtonDown({ param($src, $e)
        if ($Wv.AdOn -and $Wv.Ctl -and $Wv.Ctl.IsMouseOver) { return }
        if ($e.ClickCount -ge 2) { if ($VideoOk) { [UmMirror]::Focus() } } else { try { $src.DragMove() } catch {} } })
    $pw.Add_MouseEnter({ Anim $PopUI.Btns $OP 1 220 0 'Soft' })
    $pw.Add_MouseLeave({ Anim $PopUI.Btns $OP 0 300 0 'Soft' })
    $PopUI.Play.Add_Click({ Toggle-VideoPlay })   # only the video, never Spotify
    $PopUI.Back.Add_Click({ Close-PopOut $true })
    $PopUI.Hide.Add_Click({ Toggle-HideBrowser })
    $PopUI.Close.Add_Click({ Close-PopOut $false })
    $script:PopWin = $pw; $script:PopOpen = $true
    $pw.Show()
    # the card goes back to the music view
    if ($VideoOn) { Set-VideoMode $false }
    $vidTimer.Start()
}
function Toggle-HideBrowser {
    if (-not $VideoOk) { return }
    if ([UmMirror]::Hidden) { [UmMirror]::ShowBrowser() }
    elseif (-not [UmMirror]::HideBrowser()) { $UI.VideoStatus.Text = 'Play a YouTube video in your browser first' }
    $hid = [UmMirror]::Hidden
    $UI.HideBrowserBtn.Content = $(if ($hid) { [string][char]0xE7B4 } else { [string][char]0xE7B3 })
    $UI.HideBrowserBtn.ToolTip = $(if ($hid) { 'Bring the browser back' } else { 'Hide the browser (the video keeps playing here)' })
    if ($PopWin) { $PopUI.Hide.Content = $UI.HideBrowserBtn.Content }
}
$UI.HideBrowserBtn.Add_Click({ Toggle-HideBrowser })
$UI.PopOutBtn.Add_Click({ Open-PopOut })
$UI.VideoBtn.Add_Click({ if ($PopOpen) { Close-PopOut $true } else { Set-VideoMode (-not $VideoOn) }; try { Update-VideoBtn (([string]$M.Proc).ToLowerInvariant() -match $BrowserIds) } catch {} })
$UI.VideoLayer.Add_MouseLeftButtonDown({ param($src, $e) if ($e.ClickCount -ge 2 -and $VideoOk) { [UmMirror]::Focus() } })

$UI.LyricsBtn.Add_Click({
    $S.Lyrics = -not $S.Lyrics; Update-LyricsBtn
    if (-not $S.Lyrics) { Set-LyricText '' } else { $Ly.Current = -2 }
    Update-TrayItems; Queue-Save })

# ------------------------------------------------------------------ equalizer view
$G = @{ W = 0; H = 0; PadL = 14; PadR = 14; PadT = 16; PadB = 26; N = 120; Curve = $null; Fill = $null; Tip = $null; TipText = $null }
function GX([double]$f) { $G.PadL + 6 + [Math]::Log10($f / 32.0) / [Math]::Log10(16000 / 32.0) * ($G.W - $G.PadL - $G.PadR - 12) }
function GY([double]$db) { $G.PadT + ($EQ_MAX - $db) / (2 * $EQ_MAX) * ($G.H - $G.PadT - $G.PadB) }

function Build-Graph {
    $c = $UI.Graph
    $c.UpdateLayout()
    $G.W = $c.ActualWidth; $G.H = $c.ActualHeight
    if ($G.W -le 0 -or $G.H -le 0) { return }
    $c.Children.Clear()
    for ($i = 0; $i -lt 10; $i++) {
        $x = GX $Freqs[$i]
        $ln = New-Object Windows.Shapes.Rectangle
        $ln.Width = 3; $ln.Height = ($G.H - $G.PadT - $G.PadB); $ln.RadiusX = 1.5; $ln.RadiusY = 1.5; $ln.Fill = Brush '#16FFFFFF'
        [Windows.Controls.Canvas]::SetLeft($ln, $x - 1.5); [Windows.Controls.Canvas]::SetTop($ln, $G.PadT)
        [void]$c.Children.Add($ln)
        $t = New-Object Windows.Controls.TextBlock
        $t.Text = $FreqLabels[$i]; $t.Foreground = Brush '#8D8A98'; $t.FontSize = 10.5; $t.FontWeight = [Windows.FontWeights]::SemiBold
        $t.Width = 34; $t.TextAlignment = 'Center'
        [Windows.Controls.Canvas]::SetLeft($t, $x - 17); [Windows.Controls.Canvas]::SetTop($t, $G.H - $G.PadB + 7)
        [void]$c.Children.Add($t)
    }
    $zero = New-Object Windows.Shapes.Line
    $zero.X1 = $G.PadL; $zero.X2 = $G.W - $G.PadR; $zero.Y1 = (GY 0); $zero.Y2 = $zero.Y1
    $zero.Stroke = Brush '#22FFFFFF'; $zero.StrokeThickness = 1
    [void]$c.Children.Add($zero)

    $fill = New-Object Windows.Shapes.Path
    $fb = New-Object Windows.Media.LinearGradientBrush
    $fb.StartPoint = New-Object Windows.Point(0, 0); $fb.EndPoint = New-Object Windows.Point(0, 1)
    $fb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#30FFFFFF'), 0)))
    $fb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#00FFFFFF'), 1)))
    $fill.Fill = $fb
    [void]$c.Children.Add($fill); $G.Fill = $fill

    $curve = New-Object Windows.Shapes.Path
    $curve.Stroke = Brush '#F4F4F8'; $curve.StrokeThickness = 2.2; $curve.StrokeLineJoin = 'Round'
    $curve.StrokeStartLineCap = 'Round'; $curve.StrokeEndLineCap = 'Round'
    $glow = New-Object Windows.Media.Effects.DropShadowEffect
    $glow.BlurRadius = 10; $glow.ShadowDepth = 0; $glow.Color = Col '#FFFFFF'; $glow.Opacity = 0.45
    $curve.Effect = $glow
    [void]$c.Children.Add($curve); $G.Curve = $curve

    $S.Nodes = @(); $S.NodeScales = @()
    for ($i = 0; $i -lt 10; $i++) {
        $e = New-Object Windows.Shapes.Ellipse
        $e.Width = 13; $e.Height = 13; $e.Fill = Brush '#FFFFFF'; $e.Stroke = Brush '#33000000'; $e.StrokeThickness = 1
        $sh = New-Object Windows.Media.Effects.DropShadowEffect
        $sh.BlurRadius = 10; $sh.ShadowDepth = 0; $sh.Color = Col '#000000'; $sh.Opacity = 0.6
        $e.Effect = $sh
        $st = New-Object Windows.Media.ScaleTransform(1, 1)
        $e.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $e.RenderTransform = $st
        $e.IsHitTestVisible = $false
        [void]$c.Children.Add($e)
        $S.Nodes += $e; $S.NodeScales += $st
    }
    $tip = New-Object Windows.Controls.Border
    $tip.CornerRadius = New-Object Windows.CornerRadius(8)
    $tip.Background = Brush '#EE141118'; $tip.BorderBrush = Brush '#44FFFFFF'; $tip.BorderThickness = New-Object Windows.Thickness(1)
    $tip.Padding = New-Object Windows.Thickness(8, 3, 8, 3); $tip.Opacity = 0; $tip.IsHitTestVisible = $false
    $tt = New-Object Windows.Controls.TextBlock
    $tt.Foreground = Brush '#F2F2F6'; $tt.FontSize = 11; $tt.FontWeight = [Windows.FontWeights]::SemiBold
    $tip.Child = $tt
    [void]$c.Children.Add($tip); $G.Tip = $tip; $G.TipText = $tt
    Update-Graph
}

function Update-Graph {
    if (-not $G.Curve) { return }
    # the line goes smoothly through every dot (Catmull-Rom spline), with flat lead-ins to both edges
    $pts = New-Object 'System.Collections.Generic.List[Windows.Point]'
    $pts.Add((New-Object Windows.Point($G.PadL, (GY $S.Gains[0]))))
    for ($i = 0; $i -lt 10; $i++) { $pts.Add((New-Object Windows.Point((GX $Freqs[$i]), (GY $S.Gains[$i])))) }
    $pts.Add((New-Object Windows.Point(($G.W - $G.PadR), (GY $S.Gains[9]))))
    $n = $pts.Count

    $line = New-Object Windows.Media.PathFigure
    $line.StartPoint = $pts[0]
    for ($i = 0; $i -lt $n - 1; $i++) {
        $p0 = $pts[[Math]::Max(0, $i - 1)]; $p1 = $pts[$i]; $p2 = $pts[$i + 1]; $p3 = $pts[[Math]::Min($n - 1, $i + 2)]
        $c1 = New-Object Windows.Point(($p1.X + ($p2.X - $p0.X) / 6.0), ($p1.Y + ($p2.Y - $p0.Y) / 6.0))
        $c2 = New-Object Windows.Point(($p2.X - ($p3.X - $p1.X) / 6.0), ($p2.Y - ($p3.Y - $p1.Y) / 6.0))
        $line.Segments.Add((New-Object Windows.Media.BezierSegment($c1, $c2, $p2, $true)))
    }
    $lg = New-Object Windows.Media.PathGeometry
    $lg.Figures.Add($line)
    $G.Curve.Data = $lg

    # the fill is the same curve, closed along the bottom
    $area = $line.Clone()
    $yb = $G.H - $G.PadB
    $area.Segments.Add((New-Object Windows.Media.LineSegment((New-Object Windows.Point(($G.W - $G.PadR), $yb)), $false)))
    $area.Segments.Add((New-Object Windows.Media.LineSegment((New-Object Windows.Point($G.PadL, $yb)), $false)))
    $area.IsClosed = $true
    $ag = New-Object Windows.Media.PathGeometry
    $ag.Figures.Add($area)
    $G.Fill.Data = $ag

    $alpha = if ($S.Enabled) { 1.0 } else { 0.35 }
    $G.Curve.Opacity = $alpha; $G.Fill.Opacity = $alpha
    for ($i = 0; $i -lt 10; $i++) {
        [Windows.Controls.Canvas]::SetLeft($S.Nodes[$i], (GX $Freqs[$i]) - 6.5)
        [Windows.Controls.Canvas]::SetTop($S.Nodes[$i], (GY $S.Gains[$i]) - 6.5)
        $S.Nodes[$i].Opacity = $alpha
    }
}

function Show-Tip([int]$i) {
    $gain = $S.Gains[$i]
    $sign = if ($gain -gt 0) { '+' } else { '' }
    $G.TipText.Text = $FreqLabels[$i] + ' Hz  ' + $sign + $gain.ToString('0.0', $inv) + ' dB'
    $G.Tip.Measure((New-Object Windows.Size([double]::PositiveInfinity, [double]::PositiveInfinity)))
    $tw = $G.Tip.DesiredSize.Width
    $x = [Math]::Min($G.W - $tw - 4, [Math]::Max(4, (GX $Freqs[$i]) - $tw / 2))
    $y = (GY $gain) - 34
    if ($y -lt 2) { $y = (GY $gain) + 14 }
    [Windows.Controls.Canvas]::SetLeft($G.Tip, $x); [Windows.Controls.Canvas]::SetTop($G.Tip, $y)
    Anim $G.Tip $OP 1 120
}
function Hide-Tip { if ($G.Tip) { Anim $G.Tip $OP 0 260 } }
function Nearest-Band([double]$x) {
    $best = 0; $bd = 1e9
    for ($i = 0; $i -lt 10; $i++) { $d = [Math]::Abs((GX $Freqs[$i]) - $x); if ($d -lt $bd) { $bd = $d; $best = $i } }
    return $best
}
function Set-Hover([int]$i) {
    if ($i -eq $S.HoverIdx) { return }
    if ($S.HoverIdx -ge 0 -and $S.HoverIdx -lt $S.NodeScales.Count) {
        $old = $S.NodeScales[$S.HoverIdx]
        Anim $old ([Windows.Media.ScaleTransform]::ScaleXProperty) 1 180; Anim $old ([Windows.Media.ScaleTransform]::ScaleYProperty) 1 180
    }
    $S.HoverIdx = $i
    if ($i -ge 0) {
        $st = $S.NodeScales[$i]
        Anim $st ([Windows.Media.ScaleTransform]::ScaleXProperty) 1.35 180; Anim $st ([Windows.Media.ScaleTransform]::ScaleYProperty) 1.35 180
    }
}
function Mark-Custom { if ($S.Preset -ne 'Custom') { $S.Preset = 'Custom'; Build-Chips } }
function Set-Gain([int]$i, [double]$db) {
    $db = [Math]::Round([Math]::Min($EQ_MAX, [Math]::Max(-$EQ_MAX, $db)) * 2) / 2
    if ($S.Gains[$i] -eq $db) { return }
    $S.Gains[$i] = $db
    Mark-Custom; Update-Graph; Show-Tip $i; Queue-Save
}
function Gain-FromY([double]$y) { $EQ_MAX - ($y - $G.PadT) / ($G.H - $G.PadT - $G.PadB) * (2 * $EQ_MAX) }

$UI.Graph.Add_MouseLeftButtonDown({ param($src, $e)
    $pos = $e.GetPosition($UI.Graph); $i = Nearest-Band $pos.X
    if ($e.ClickCount -ge 2) { Set-Gain $i 0; $e.Handled = $true; return }
    $S.DragIdx = $i; [void]$UI.Graph.CaptureMouse(); Set-Hover $i; Set-Gain $i (Gain-FromY $pos.Y); Show-Tip $i
    $e.Handled = $true })
$UI.Graph.Add_MouseMove({ param($src, $e)
    $pos = $e.GetPosition($UI.Graph)
    if ($S.DragIdx -ge 0) { Set-Gain $S.DragIdx (Gain-FromY $pos.Y); return }
    $i = Nearest-Band $pos.X
    if ([Math]::Abs((GX $Freqs[$i]) - $pos.X) -lt 14) { Set-Hover $i; Show-Tip $i } else { Set-Hover -1; Hide-Tip } })
$UI.Graph.Add_MouseLeftButtonUp({ param($src, $e) $S.DragIdx = -1; $UI.Graph.ReleaseMouseCapture(); $e.Handled = $true })
$UI.Graph.Add_MouseLeave({ if ($S.DragIdx -lt 0) { Set-Hover -1; Hide-Tip } })
$UI.Graph.Add_MouseWheel({ param($src, $e)
    if ($S.HoverIdx -ge 0) { Set-Gain $S.HoverIdx ($S.Gains[$S.HoverIdx] + 0.5 * [Math]::Sign($e.Delta)); $e.Handled = $true } })

# smooth morph between EQ settings
$tweenTimer = New-Object Windows.Threading.DispatcherTimer
$tweenTimer.Interval = [TimeSpan]::FromMilliseconds(16)
$tweenTimer.Add_Tick({
    $tw = $S.Tween
    if (-not $tw) { $tweenTimer.Stop(); return }
    $k = [Math]::Min(1.0, ([DateTime]::Now - $tw.Start).TotalMilliseconds / $tw.Ms)
    $ez = 1 - [Math]::Pow(1 - $k, 3)
    for ($i = 0; $i -lt 10; $i++) { $S.Gains[$i] = $tw.From[$i] + ($tw.To[$i] - $tw.From[$i]) * $ez }
    Update-Graph
    if ($k -ge 1) { $tweenTimer.Stop(); $S.Tween = $null; for ($i = 0; $i -lt 10; $i++) { $S.Gains[$i] = [double]$tw.To[$i] }; Update-Graph; Sync-Edit; Queue-Save } })
function Tween-To($gains, [int]$ms = 380) {
    $S.Tween = @{ Start = [DateTime]::Now; Ms = $ms; From = [double[]]$S.Gains.Clone(); To = [double[]]@($gains) }
    $tweenTimer.Start()
}

function Apply-Preset([string]$name) {
    $p = if ($BuiltIn.Contains($name)) { $BuiltIn[$name] } elseif ($UserPresets.Contains($name)) { $UserPresets[$name] } else { $null }
    if (-not $p) { return }
    $S.Preset = $name; $S.Bass = [bool]$p.Bass
    Tween-To $p.Gains
    Build-Chips; Queue-Save
}

function New-Chip([string]$text, [string]$tag, [bool]$active) {
    $b = New-Object Windows.Controls.Button
    $b.Style = $window.FindResource('Chip')
    $b.Content = $text; $b.Tag = $tag
    if ($active) { $b.Background = $window.FindResource('Chrome'); $b.Foreground = Brush '#0C0B10' }
    $b.Add_Click({ param($src, $e) Chip-Click ([string]$src.Tag) })
    $b.Add_MouseRightButtonUp({ param($src, $e) Chip-Remove ([string]$src.Tag); $e.Handled = $true })
    [void]$UI.Chips.Children.Add($b)
    return $b
}

function Build-Chips {
    $UI.Chips.Children.Clear()
    if ($S.Preset -eq 'Custom') { [void](New-Chip 'Custom' 'p:Custom' $true) }
    $cc = New-Chip ([string][char]0x2726 + ' Community') 'community' $false; try { Set-CommLook $cc } catch {}
    [void](New-Chip ('+ Save') 'save' $false)
    $bl = New-Chip 'Bass lift' 'bass' $false
    if ($S.Bass) { $bl.Background = Brush (Acc 'CC') }
    foreach ($k in $BuiltIn.Keys) { [void](New-Chip $k ('p:' + $k) ($S.Preset -eq $k)) }
    foreach ($k in $UserPresets.Keys) { [void](New-Chip $k ('p:' + $k) ($S.Preset -eq $k)) }
}

function Chip-Click([string]$tag) {
    if ($tag -eq 'save') {
        $UI.SaveRow.Visibility = 'Visible'; $UI.SaveName.Text = ''; [void]$UI.SaveName.Focus()
        return
    }
    if ($tag -eq 'community') { Go-Community; return }
    if ($tag -eq 'bass') { $S.Bass = -not $S.Bass; Mark-Custom; Build-Chips; Update-Graph; Queue-Save; return }
    if ($tag -like 'p:*') { $name = $tag.Substring(2); if ($name -ne 'Custom') { Apply-Preset $name } }
}

function Chip-Remove([string]$tag) {
    if ($tag -notlike 'p:*') { return }
    $name = $tag.Substring(2)
    if (-not $UserPresets.Contains($name)) { return }
    $r = [System.Windows.MessageBox]::Show("Delete the preset '$name'?", 'Unmusique', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    $UserPresets.Remove($name); Save-Presets
    if ($S.Preset -eq $name) { $S.Preset = 'Custom' }
    Build-Chips
}

$UI.SaveName.Add_TextChanged({ $UI.SaveHint.Visibility = if ($UI.SaveName.Text) { 'Collapsed' } else { 'Visible' } })
$UI.SaveName.Add_KeyDown({ param($src, $e)
    if ($e.Key -eq 'Escape') { $UI.SaveRow.Visibility = 'Collapsed'; $e.Handled = $true; return }
    if ($e.Key -ne 'Return') { return }
    $name = $UI.SaveName.Text.Trim()
    if ($name -and -not $BuiltIn.Contains($name) -and $name -ne 'Custom') {
        $UserPresets[$name] = @{ Gains = [double[]]$S.Gains.Clone(); Bass = $S.Bass }
        Save-Presets; $S.Preset = $name; Build-Chips; Queue-Save
    }
    $UI.SaveRow.Visibility = 'Collapsed'
    $e.Handled = $true })


# preamp = the volume, 0% (silent) to 400% (+12 dB)
function Update-Preamp {
    $Sl.Pre.Tgt = Pre-Frac ([double]$S.Preamp)
    $Sl.Pre.Fast = $M.PreDrag
    if ($window.IsVisible -and $S.Expanded) { Start-Smooth }
    $UI.PreText.Text = $(if ((Pre-Pct ([double]$S.Preamp)) -le 0) { 'Muted' } else { [string](Pre-Pct ([double]$S.Preamp)) + '%' })
    $UI.PreText.ToolTip = Pre-Db ([double]$S.Preamp)
}
function Pre-FromX([double]$x) {
    $w = $UI.PreTrack.ActualWidth
    if ($w -le 16) { return }
    $pf = [Math]::Min([double]1.0, [Math]::Max([double]0.0, ([double]$x - 8) / ($w - 16)))
    $S.Preamp = Pre-FromFrac $pf
    Update-Preamp; Queue-Save
}
$UI.PreTrack.Add_MouseLeftButtonDown({ param($src, $e) $M.PreDrag = $true; [void]$UI.PreTrack.CaptureMouse(); Pre-FromX ($e.GetPosition($UI.PreTrack).X); $e.Handled = $true })
$UI.PreTrack.Add_MouseMove({ param($src, $e) if ($M.PreDrag) { Pre-FromX ($e.GetPosition($UI.PreTrack).X) } })
$UI.PreTrack.Add_MouseLeftButtonUp({ param($src, $e)
    $M.PreDrag = $false; $Sl.Pre.Fast = $false; $UI.PreTrack.ReleaseMouseCapture()
    if (-not $UI.PreTrack.IsMouseOver) { Hover-Slider $UI.PreBg $UI.PreFill $UI.PreThumb $UI.PreThumbScale 4 6 $false $true }
    $e.Handled = $true })
$UI.PreTrack.Add_SizeChanged({ Draw-Slider $Sl.Pre })

# the EQ you hear follows what's playing: Spotify -> Spotify EQ, a browser -> Browser EQ, anything else -> All audio
# All audio always runs through Equalizer APO; Spotify and Browser EQs run alongside it through per-app EQ
function Update-ActiveEq {
    $want = $(if ($S.Channels) { 'Master' } else { Profile-Of ([string]$M.App) })
    if ($want -eq [string]$S.Active) { return }
    $S.Active = $want
    if (-not $S.Channels) { Write-Log 'eq' ('now using the ' + (Profile-Label $want) + ' EQ (it follows what''s playing)') }
    Apply-Eq
    try { Refresh-Channels } catch {}
}
# Keep it simple: Spotify and music players use the Spotify EQ, browsers the Browser EQ, everything else Master
function Profile-Of([string]$app) {
    $pr0 = ([string]$M.Proc).ToLowerInvariant()
    if ($app -eq 'Spotify' -or ($ChanApps -and $ChanApps['Media'] -contains $pr0)) { return 'Media' }
    if ($app -in @('Chrome', 'Edge', 'Firefox', 'Opera', 'Brave', 'Vivaldi') -or $pr0 -match $BrowserIds -or ($ChanApps -and $ChanApps['Browser'] -contains $pr0)) { return 'Browser' }
    return 'Master'
}
function Profile-Label([string]$p) { if ($ChanInfo -and $ChanInfo[$p]) { return $ChanInfo[$p].Label } return $p }
$ProfileIcons = @{ Master = [string][char]0xE995; Game = [string][char]0xE7FC; Chat = [string][char]0xE8BD; Media = [string][char]0xE8D6; Browser = [string][char]0xE774; Aux = [string][char]0xE71D; Mic = [string][char]0xE720 }

# corner button on the album art: which EQ you're editing (all three stay saved; the one that's ON follows the music)
function Update-Seg {
    try { Build-EqTargets } catch {}
    $UI.ProfileText.Text = Profile-Label $S.Edit
    $UI.ProfileIcon.Text = $ProfileIcons[$S.Edit]
    $UI.ProfileBtn.ToolTip = 'Editing the ' + (Profile-Label $S.Edit) + ' EQ. Click to edit another one.' + "`n" + 'All three stay saved; nothing switches by itself.'
    $UI.ProfileText.Foreground = Brush '#F4F4F8'
    $UI.ProfileIcon.Foreground = Brush $(if ($S.Enabled) { (Acc) } else { '#8E8B99' })
}

function Update-AppEqPill {
    # only on the EQ page, and only until per-app EQ is up and running
    $live = $false
    if ($S.Channels) { foreach ($pn in $ChanRouted) { try { if ((Get-RouteState $pn) -eq 'live') { $live = $true } } catch {} } }
    $want = ($S.View -eq 'Eq' -and -not $live -and -not $S.ChannelsDeclined)
    $UI.AppEqPillText.Text = $(if (-not $S.Channels) { 'Recommended download  ' + [char]0x00B7 + '  Channels' } else { 'Finish setting up your channels' })
    $UI.AppEqPill.ToolTip = 'Give Game, Chat, Media, Aux and Mic their own EQ and volume, all at once. Click to see how it works.'
    if ($want -and $UI.AppEqPill.Visibility -ne 'Visible') {
        $UI.AppEqPill.Visibility = 'Visible'
        Keys $UI.AppEqPill $OP @(@(0, 0), @(160, 0, 'Linear'), @(460, 1, 'Soft'))
        Keys $UI.AppEqPillY $TY @(@(0, 8), @(160, 8, 'Linear'), @(560, 0, 'Back'))
        $gp = New-Object Windows.Media.Animation.DoubleAnimation
        $gp.From = 4; $gp.To = 12; $gp.AutoReverse = $true; $gp.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
        $gp.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(1100)); $gp.EasingFunction = New-Ease 'Soft'
        $UI.AppEqPillGlow.BeginAnimation([Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $gp)
    } elseif (-not $want -and $UI.AppEqPill.Visibility -eq 'Visible') { $UI.AppEqPill.Visibility = 'Collapsed' }
    # the version tag steps aside while it's there
    $vis = $(if ($UI.AppEqPill.Visibility -eq 'Visible') { 0.0 } else { 1.0 })
    Anim $UI.LogsBtn $OP $vis 200; $UI.LogsBtn.IsHitTestVisible = ($vis -gt 0)
}
function Update-EqStatus {
    try { Update-AppEqPill } catch {}
    if (-not $S.Enabled) { $UI.EqDot.Fill = Brush '#77747F'; $UI.EqStatus.Text = (Profile-Label $S.Edit) + ' EQ is off'; return }
    $UI.EqDot.Fill = Brush '#7CF2A6'
    $UI.EqStatus.Text = (Edit-Status)
}
# "Editing the Spotify EQ", plus which one you're hearing if it's a different one
function Edit-Status {
    $apps1 = @($ChanAppsNow[[string]$S.Edit])
    $t = 'Editing ' + $(if ($apps1.Count -eq 1) { Get-AppName $apps1[0] } elseif ($apps1.Count -gt 1) { (Profile-Label $S.Edit) + ' (' + (($apps1 | Select-Object -First 3 | ForEach-Object { Get-AppName $_ }) -join ', ') + $(if ($apps1.Count -gt 3) { '...' } else { '' }) + ')' } else { Profile-Label $S.Edit }) + $(if ($S.Edit -eq 'Master') { ' (everything, last)' } else { '' })
    if ($S.Channels -and $S.StreamMode) { return ($t + '  ·  streaming mode: straight to your speakers' + $(if ([string]$S.Edit -eq 'Game') { ', EQ on while a game plays' } elseif ([string]$S.Edit -ne 'Master') { ', EQ resting' } else { '' })) }
    if ($S.Channels -and [string]$S.Edit -eq 'Game' -and (Is-Direct 'Game')) { return ($t + '  ·  no delay  ·  ' + $(if ($GameLive) { 'EQ and boost on now (a game is playing)' } else { 'EQ and boost turn on while a game plays' })) }
    if ($S.Channels -and (Is-Direct ([string]$S.Edit))) { return ($t + '  ·  straight to your speakers: volume only, no channel EQ') }
    if (-not $S.Channels) {
        # kept simple: say which EQ you're hearing right now
        $t += $(if ([string]$S.Edit -eq 'Master') { '  ·  shapes everything' + $(if ([string]$S.Active -ne 'Master') { ', plus ' + (Profile-Label ([string]$S.Active)) + ' on top' } else { '' }) } elseif ([string]$S.Active -eq [string]$S.Edit) { '  ·  on top of Master now' } else { '  ·  used when ' + (Profile-Label ([string]$S.Edit)) + ' plays' })
        return $t
    }
    if ($S.Edit -ne 'Master') {
        $rs = 'off'; try { $rs = Get-RouteState $S.Edit } catch {}
        $t += $(switch ($rs) { 'live' { '  ·  playing' } 'waiting' { '  ·  quiet right now' } 'off' { '  ·  channels are off' } 'none' { '  ·  no cable yet' } default { '  ·  ' + $rs } })
    }
    return $t
}


# open a profile in the editor (its curve morphs in)
function Load-Edit([string]$name) {
    if ($name -eq $S.Edit) { return }
    Sync-Edit
    $S.Edit = $name
    $pr = $S.Profiles[$name]
    $S.Bass = [bool]$pr.Bass; $S.Preset = [string]$pr.Preset; $S.Preamp = [double]$pr.Preamp; $S.Enabled = [bool]$pr.On
    Tween-To $pr.Gains 360
    try { Update-EqSwitch } catch {}
    if ($S.View -eq 'Eq') { Build-Chips }
    Update-Preamp
}

# All audio -> Spotify -> Browser -> All audio: pick which EQ to edit. It doesn't change which one you hear.
function Set-Target([string]$name) {
    Sync-Edit
    Load-Edit $name
    if ($name -ne 'Master' -and -not $S.Channels -and -not $S.AppEqSeen) { $S.AppEqSeen = $true; Show-View 'AppEq' }
    Update-Seg; Update-EqStatus; Queue-Save
    Keys $UI.ProfileText $OP @(@(0, 0), @(380, 1, 'Soft'))
    Keys $UI.ProfileTextY $TY @(@(0, 8), @(420, 0, 'Out'))
    Keys $UI.ProfileIcon $OP @(@(0, 0), @(60, 0, 'Linear'), @(420, 1, 'Soft'))
    Keys $UI.ProfileIconY $TY @(@(0, 8), @(60, 8, 'Linear'), @(460, 0, 'Out'))
}
$UI.ProfileBtn.Add_Click({
    $sh0 = @(Shown-Channels); $next = $sh0[([Array]::IndexOf($sh0, [string]$S.Edit) + 1) % $sh0.Count]
    Set-Target $next })


function Update-EqSwitch {
    if ($S.Enabled) {
        $UI.EqSwitch.Background = $window.FindResource('Chrome'); $UI.EqKnob.Fill = Brush '#0C0B10'
        $UI.EqKnob.Margin = New-Object Windows.Thickness(23, 0, 0, 0)
    } else {
        $UI.EqSwitch.Background = Brush '#2AFFFFFF'; $UI.EqKnob.Fill = Brush '#D9D7E2'
        $UI.EqKnob.Margin = New-Object Windows.Thickness(3, 0, 0, 0)
    }
    Update-EqStatus; Update-Seg
    Update-Graph
}
$UI.EqSwitch.Add_MouseLeftButtonDown({ param($src, $e) $S.Enabled = -not $S.Enabled; Update-EqSwitch; Update-TrayItems; Queue-Save; $e.Handled = $true })

# ------------------------------------------------------------------ channels: Master, Game, Chat, Media, Aux, Mic (like SteelSeries Sonar)
# Windows mixes every app's sound together before an EQ can touch it, so real per-channel EQ needs each channel to have
# its own path. Each of Game, Chat, Media and Aux is a virtual audio cable (VB-CABLE): apps are sent to a cable, Unmusique
# picks the cable's sound up, runs that channel's EQ / volume / mute on it and plays it to your real speakers.
# Master is Equalizer APO on those speakers, so it shapes everything last without touching the channels' own settings.
# Mic goes the other way: your real microphone -> Mic EQ -> a cable whose recording end Discord uses as its mic.
# The audio engine (UmRoute) is compiled only when channels are switched on, so a problem there can't stop Unmusique.
$RouteOk = $false; $RouteFail = ''
# Master is just the overall sound (no cable). Game, Chat and Spotify each ride one of Voicemeeter's three cables
# (Input, VAIO3 / In 3 and AUX), Mic rides VB-CABLE.
# Browser: browsers only ever play to Windows' default output, so while Browser is on its cable becomes the default
# (your speakers stay where everything ends up). Anything else left on "default" plays through Browser too.
$ChanList = @('Master', 'Game', 'Chat', 'Media', 'Browser', 'Mic')
$ChanRouted = @('Game', 'Chat', 'Media', 'Browser', 'Mic')
$ChanApp = @('Game', 'Chat', 'Media', 'Browser')
# which cables a channel may use
function Cable-Kind([string]$name) { if ($name -match 'Voicemeeter') { return 'vm' }; if ($name -match '^CABLE (Input|Output)|VB-Audio Virtual Cable|VB-Audio Cable\b|\bVB-CABLE\b|Hi-?Fi Cable') { return 'vb' }; return '' }
# a device can be passed in whole (its driver name counts too), or just a name
function Cable-Fits([string]$cn, $dev) { $nm = $(if ($dev -is [hashtable]) { [string]$dev.Name + ' ' + [string]$dev.Iface } else { [string]$dev }); $k0 = Cable-Kind $nm; if ($cn -eq 'Mic') { return ($k0 -eq 'vb') }; return ($k0 -eq 'vm') }
$ChanInfo = @{
    Master = @{ Label = 'Master'; Icon = [string][char]0xE995; Tip = 'Everything you hear, shaped last (on your speakers)' }
    Game   = @{ Label = 'Game';   Icon = [string][char]0xE7FC; Tip = 'Your games' }
    Chat   = @{ Label = 'Chat';   Icon = [string][char]0xE8BD; Tip = 'Discord and other voice chat' }
    Media  = @{ Label = 'Spotify'; Icon = [string][char]0xE8D6; Tip = 'Media: Spotify and music players' }
    Browser = @{ Label = 'Browser'; Icon = [string][char]0xE774; Tip = 'Media: YouTube and everything in your browser' }
    Aux    = @{ Label = 'Aux';    Icon = [string][char]0xE71D; Tip = 'Every other app' }
    Mic    = @{ Label = 'Mic';    Icon = [string][char]0xE720; Tip = 'Your microphone, before Discord hears it' }
}
$RouteIds = @{ Game = ''; Chat = ''; Media = ''; Browser = ''; Aux = ''; Mic = '' }
$PerAppGreen = @{ Hot = '#3DDC84'; Soft = '#9BF0BE'; Bg = '#143DDC84'; Bd = '#383DDC84'; Text = '#CFF7DE' }
$routeCs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Diagnostics;

// Per-app EQ: an app (Spotify, a browser) plays into its own virtual cable; this picks the cable up (loopback),
// runs that app's EQ on it and plays it out of your real speakers. Several of these run side by side.
public static class UmRoute
{
    // ---------------------------------------------------------------- Core Audio interfaces
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCo { }
    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int Item(int index, out IMMDevice device);
    }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore props);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }
    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetAt(int index, out PROPERTYKEY key);
        [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT value);
        [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT value);
        [PreserveSig] int Commit();
    }
    [StructLayout(LayoutKind.Sequential)] struct PROPERTYKEY { public Guid fmtid; public int pid; }
    [StructLayout(LayoutKind.Sequential)] struct PROPVARIANT { public ushort vt; public ushort r1, r2, r3; public IntPtr p; public IntPtr p2; }
    [DllImport("ole32.dll")] static extern int PropVariantClear(ref PROPVARIANT pv);

    [ComImport, Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioClient {
        [PreserveSig] int Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr sessionGuid);
        [PreserveSig] int GetBufferSize(out uint frames);
        [PreserveSig] int GetStreamLatency(out long latency);
        [PreserveSig] int GetCurrentPadding(out uint padding);
        [PreserveSig] int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
        [PreserveSig] int GetMixFormat(out IntPtr format);
        [PreserveSig] int GetDevicePeriod(out long defPeriod, out long minPeriod);
        [PreserveSig] int Start();
        [PreserveSig] int Stop();
        [PreserveSig] int Reset();
        [PreserveSig] int SetEventHandle(IntPtr handle);
        [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }
    [ComImport, Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioCaptureClient {
        [PreserveSig] int GetBuffer(out IntPtr data, out uint frames, out uint flags, out ulong devicePos, out ulong qpcPos);
        [PreserveSig] int ReleaseBuffer(uint frames);
        [PreserveSig] int GetNextPacketSize(out uint frames);
    }
    [ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioRenderClient {
        [PreserveSig] int GetBuffer(uint frames, out IntPtr data);
        [PreserveSig] int ReleaseBuffer(uint frames, uint flags);
    }
    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionManager2 {
        [PreserveSig] int GetAudioSessionControl(IntPtr guid, int flags, out IntPtr ctl);
        [PreserveSig] int GetSimpleAudioVolume(IntPtr guid, int flags, out IntPtr vol);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator e);
    }
    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionEnumerator {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetSession(int index, out IAudioSessionControl2 session);
    }
    [ComImport, Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl2 {
        [PreserveSig] int GetState(out int state);
        [PreserveSig] int GetDisplayName(out IntPtr name);
        [PreserveSig] int SetDisplayName(IntPtr name, IntPtr ctx);
        [PreserveSig] int GetIconPath(out IntPtr path);
        [PreserveSig] int SetIconPath(IntPtr path, IntPtr ctx);
        [PreserveSig] int GetGroupingParam(out Guid g);
        [PreserveSig] int SetGroupingParam(IntPtr g, IntPtr ctx);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int GetSessionIdentifier(out IntPtr id);
        [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr id);
        [PreserveSig] int GetProcessId(out uint pid);
    }

    [ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISimpleAudioVolume {
        [PreserveSig] int SetMasterVolume(float level, ref Guid ctx);
        [PreserveSig] int GetMasterVolume(out float level);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }

    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterInformation {
        [PreserveSig] int GetPeakValue(out float peak);
    }

    const int eRender = 0, DEVICE_STATE_ACTIVE = 1, CLSCTX_ALL = 23;
    const int SHARED = 0, LOOPBACK = 0x00020000, AUTOCONVERT = unchecked((int)0x80000000), SRC_QUALITY = 0x08000000;
    static Guid IID_IAudioClient = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
    static Guid IID_Capture = new Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
    static Guid IID_Render = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
    static Guid IID_SessMgr2 = new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");
    static PROPERTYKEY PKEY_FriendlyName = new PROPERTYKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
    static Guid FLOAT_SUB = new Guid("00000003-0000-0010-8000-00aa00389b71");

    static IMMDeviceEnumerator Enum() { return (IMMDeviceEnumerator)new MMDeviceEnumeratorCo(); }

    static string NameOf(IMMDevice d) {
        IPropertyStore ps;
        if (d.OpenPropertyStore(0, out ps) != 0 || ps == null) return "";
        PROPVARIANT v; PROPERTYKEY k = PKEY_FriendlyName;
        if (ps.GetValue(ref k, out v) != 0) return "";
        string s = (v.vt == 31 && v.p != IntPtr.Zero) ? Marshal.PtrToStringUni(v.p) : "";
        PropVariantClear(ref v);
        return s ?? "";
    }

    // the driver's own name for a device ("VB-Audio Virtual Cable", "VB-Audio Voicemeeter VAIO"): unlike the
    // device's name it doesn't change when the device is renamed
    static PROPERTYKEY PKEY_IfaceName = new PROPERTYKEY { fmtid = new Guid("026e516e-b814-414b-83cd-856d6fef4822"), pid = 2 };
    public static string IfaceOfId(string id) {
        try {
            IMMDevice d; if (Enum().GetDevice(id, out d) != 0 || d == null) return "";
            IPropertyStore ps; if (d.OpenPropertyStore(0, out ps) != 0 || ps == null) return "";
            PROPVARIANT v; PROPERTYKEY k = PKEY_IfaceName;
            if (ps.GetValue(ref k, out v) != 0) return "";
            string s = (v.vt == 31 && v.p != IntPtr.Zero) ? Marshal.PtrToStringUni(v.p) : "";
            PropVariantClear(ref v);
            return s ?? "";
        } catch { return ""; }
    }

    // renames a playback device (what apps show in their output list), e.g. a virtual cable to "Unmusique Game".
    // Returns "ok", "denied" (needs to be run as administrator) or an error.
    static PROPERTYKEY PKEY_DeviceDesc = new PROPERTYKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 2 };
    public static string Rename(string deviceId, string newName) {
        try {
            IMMDevice d; if (Enum().GetDevice(deviceId, out d) != 0 || d == null) return "device not found";
            IPropertyStore ps; int hr = d.OpenPropertyStore(2 /* STGM_READWRITE */, out ps);
            if (hr == unchecked((int)0x80070005)) return "denied";
            if (hr != 0 || ps == null) return "error " + hr.ToString("X8");
            PROPVARIANT v = new PROPVARIANT(); v.vt = 31; v.p = Marshal.StringToCoTaskMemUni(newName);
            PROPERTYKEY k = PKEY_DeviceDesc;
            try {
                hr = ps.SetValue(ref k, ref v);
                if (hr == unchecked((int)0x80070005)) return "denied";
                if (hr != 0) return "error " + hr.ToString("X8");
                hr = ps.Commit();
                if (hr == unchecked((int)0x80070005)) return "denied";
                return hr == 0 ? "ok" : "error " + hr.ToString("X8");
            } finally { Marshal.FreeCoTaskMem(v.p); }
        } catch (UnauthorizedAccessException) { return "denied"; }
        catch (Exception ex) { return "error: " + ex.Message; }
    }

    // ---- a spare output used as a channel: muted, so it's silent, while Unmusique still picks up what plays into it
    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume {
        [PreserveSig] int RegisterControlChangeNotify(IntPtr n); [PreserveSig] int UnregisterControlChangeNotify(IntPtr n);
        [PreserveSig] int GetChannelCount(out uint c);
        [PreserveSig] int SetMasterVolumeLevel(float db, ref Guid ctx); [PreserveSig] int SetMasterVolumeLevelScalar(float v, ref Guid ctx);
        [PreserveSig] int GetMasterVolumeLevel(out float db); [PreserveSig] int GetMasterVolumeLevelScalar(out float v);
        [PreserveSig] int SetChannelVolumeLevel(uint ch, float db, ref Guid ctx); [PreserveSig] int SetChannelVolumeLevelScalar(uint ch, float v, ref Guid ctx);
        [PreserveSig] int GetChannelVolumeLevel(uint ch, out float db); [PreserveSig] int GetChannelVolumeLevelScalar(uint ch, out float v);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }
    static IAudioEndpointVolume EndpointVol(string id) {
        IMMDevice d; if (Enum().GetDevice(id, out d) != 0 || d == null) return null;
        object o; Guid g = typeof(IAudioEndpointVolume).GUID;
        if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) return null;
        return o as IAudioEndpointVolume;
    }
    public static bool SetOutputMute(string id, bool mute) {
        try { var v = EndpointVol(id); if (v == null) return false; Guid ctx = Guid.Empty; return v.SetMute(mute, ref ctx) == 0; } catch { return false; }
    }
    public static int OutputMuted(string id) {
        try { var v = EndpointVol(id); if (v == null) return -1; bool m; if (v.GetMute(out m) != 0) return -1; return m ? 1 : 0; } catch { return -1; }
    }

    // every playback device as "id|name" lines
    public static string[] Outputs() {
        var list = new List<string>();
        IMMDeviceCollection col;
        if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return list.ToArray();
        int n; col.GetCount(out n);
        for (int i = 0; i < n; i++) {
            IMMDevice d; if (col.Item(i, out d) != 0) continue;
            string id; d.GetId(out id);
            list.Add(id + "|" + NameOf(d));
        }
        return list.ToArray();
    }

    // every recording device (microphones, and the cables' recording ends) as "id|name"
    public static string[] Inputs() {
        var list = new List<string>();
        IMMDeviceCollection col;
        if (Enum().EnumAudioEndpoints(1 /* eCapture */, DEVICE_STATE_ACTIVE, out col) != 0) return list.ToArray();
        int n; col.GetCount(out n);
        for (int i = 0; i < n; i++) {
            IMMDevice d; if (col.Item(i, out d) != 0) continue;
            string id; d.GetId(out id);
            list.Add(id + "|" + NameOf(d));
        }
        return list.ToArray();
    }
    public static string DefaultInputId() {
        IMMDevice d;
        if (Enum().GetDefaultAudioEndpoint(1, 0, out d) != 0 || d == null) return "";
        string id; d.GetId(out id); return id ?? "";
    }
    // a device's name from its id ("" if it's gone)
    public static string NameOfId(string id) {
        try { IMMDevice d; if (Enum().GetDevice(id, out d) != 0 || d == null) return ""; return NameOf(d); } catch { return ""; }
    }

    // ---- make a device the Windows default (the same thing the Sound panel's "Set Default" does)
    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] class PolicyConfigCo { }
    [ComImport, Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig {
        [PreserveSig] int GetMixFormat(); [PreserveSig] int GetDeviceFormat(); [PreserveSig] int ResetDeviceFormat(); [PreserveSig] int SetDeviceFormat();
        [PreserveSig] int GetProcessingPeriod(); [PreserveSig] int SetProcessingPeriod(); [PreserveSig] int GetShareMode(); [PreserveSig] int SetShareMode();
        [PreserveSig] int GetPropertyValue(); [PreserveSig] int SetPropertyValue();
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int role);
        [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int visible);
    }
    // switch a cable off and straight back on (what the Sound panel's Disable / Enable does). Apps playing into it have
    // to reopen their sound, and then they go wherever Windows now sends them: the way to move apps that don't follow a
    // change while they play (Spotify). Returns "" when it worked, else what went wrong.
    public static string Nudge(string deviceId) {
        try {
            var pc = (IPolicyConfig)new PolicyConfigCo();
            int h1 = pc.SetEndpointVisibility(deviceId, 0);
            if (h1 != 0) return "off: 0x" + h1.ToString("X8");
            Thread.Sleep(300);
            int h2 = pc.SetEndpointVisibility(deviceId, 1);
            for (int i = 0; i < 5 && h2 != 0; i++) { Thread.Sleep(200); h2 = pc.SetEndpointVisibility(deviceId, 1); }
            return h2 == 0 ? "" : "on: 0x" + h2.ToString("X8");
        } catch (Exception ex) { try { ((IPolicyConfig)new PolicyConfigCo()).SetEndpointVisibility(deviceId, 1); } catch { } return ex.Message; }
    }
    // one role only: 0 = games/system sounds, 1 = music & video, 2 = voice chat
    public static bool SetDefaultOutputRole(string deviceId, int role) {
        try { var pc = (IPolicyConfig)new PolicyConfigCo(); return pc.SetDefaultEndpoint(deviceId, role) == 0; } catch { return false; }
    }
    public static string DefaultOutputIdRole(int role) {
        IMMDevice d;
        if (Enum().GetDefaultAudioEndpoint(eRender, role, out d) != 0 || d == null) return "";
        string id; d.GetId(out id); return id ?? "";
    }
    public static bool SetDefaultOutput(string deviceId) {
        try {
            var pc = (IPolicyConfig)new PolicyConfigCo();
            bool ok = true;
            for (int role = 0; role < 3; role++) ok &= pc.SetDefaultEndpoint(deviceId, role) == 0;
            return ok;
        } catch { return false; }
    }

    // ---- send one app to a device (what Windows' "App volume and device preferences" page does)
    [DllImport("combase.dll")] static extern int WindowsCreateString([MarshalAs(UnmanagedType.LPWStr)] string s, int len, out IntPtr h);
    [DllImport("combase.dll")] static extern int WindowsDeleteString(IntPtr h);
    [DllImport("combase.dll")] static extern IntPtr WindowsGetStringRawBuffer(IntPtr h, out uint len);
    [DllImport("combase.dll")] static extern int RoGetActivationFactory(IntPtr classId, ref Guid iid, out IntPtr factory);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int SetPersistedFn(IntPtr self, uint pid, int flow, int role, IntPtr deviceId);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetPersistedFn(IntPtr self, uint pid, int flow, int role, out IntPtr deviceId);
    const string MMDEV = @"\\?\SWD#MMDEVAPI#", RENDER_IF = "#{e6327cad-dcec-4949-ae8a-991e976a79d2}";
    static IntPtr policyFactory = IntPtr.Zero;
    static IntPtr PolicyFactory() {
        if (policyFactory != IntPtr.Zero) return policyFactory;
        IntPtr cls; WindowsCreateString("Windows.Media.Internal.AudioPolicyConfig", 40, out cls);
        try {
            // the interface id changed in Windows 10 21H2; try the newer one first
            foreach (var iid in new[] { "ab3d4648-e242-459f-b02f-541c70306324", "2a59116d-6c4f-45e0-a74f-707e3fef9258" }) {
                Guid g = new Guid(iid); IntPtr f;
                if (RoGetActivationFactory(cls, ref g, out f) == 0 && f != IntPtr.Zero) { policyFactory = f; break; }
            }
        } finally { WindowsDeleteString(cls); }
        return policyFactory;
    }
    static IntPtr Slot(IntPtr obj, int i) { return Marshal.ReadIntPtr(Marshal.ReadIntPtr(obj), i * IntPtr.Size); }
    // deviceId "" puts the app back on the default device. Returns how many of its processes were set.
    public static int SetAppOutput(string procName, string deviceId) {
        int done = 0;
        try {
            IntPtr f = PolicyFactory(); if (f == IntPtr.Zero) return -1;
            var set = (SetPersistedFn)Marshal.GetDelegateForFunctionPointer(Slot(f, 25), typeof(SetPersistedFn));
            IntPtr h = IntPtr.Zero;
            if (!string.IsNullOrEmpty(deviceId)) { string full = MMDEV + deviceId + RENDER_IF; WindowsCreateString(full, full.Length, out h); }
            try {
                foreach (var p in Process.GetProcessesByName(procName)) {
                    bool ok = set(f, (uint)p.Id, 0 /* eRender */, 0 /* console */, h) == 0;
                    ok &= set(f, (uint)p.Id, 0, 1 /* multimedia */, h) == 0;
                    set(f, (uint)p.Id, 0, 2 /* communications: Discord's voice uses this one */, h);
                    if (ok) done++;
                }
            } finally { if (h != IntPtr.Zero) WindowsDeleteString(h); }
        } catch { return -1; }
        return done;
    }
    // where Windows sends an app ("" = the default device)
    public static string AppOutput(string procName) {
        try {
            IntPtr f = PolicyFactory(); if (f == IntPtr.Zero) return "";
            var get = (GetPersistedFn)Marshal.GetDelegateForFunctionPointer(Slot(f, 26), typeof(GetPersistedFn));
            foreach (var p in Process.GetProcessesByName(procName)) {
                IntPtr h; if (get(f, (uint)p.Id, 0, 1, out h) != 0 || h == IntPtr.Zero) continue;
                uint len; string s = Marshal.PtrToStringUni(WindowsGetStringRawBuffer(h, out len), (int)len); WindowsDeleteString(h);
                if (string.IsNullOrEmpty(s)) continue;
                int a = s.IndexOf("MMDEVAPI#", StringComparison.OrdinalIgnoreCase), b = s.LastIndexOf("#{", StringComparison.Ordinal);
                if (a >= 0 && b > a) return s.Substring(a + 9, b - a - 9);
                return s;
            }
        } catch { }
        return "";
    }
    // every app that has sound open on any output: "process|deviceId" (one line per app and device)
    // apps with sound open: "process|device". Sessions that are playing come first; an app's idle leftovers on other
    // devices (Windows keeps them until the app closes) only count when it has nothing playing anywhere
    // process names by id, kept 20 s (ids get reused once a process closes, so an old name must not stick)
    static Dictionary<uint, string> PidNames = new Dictionary<uint, string>();
    static DateTime pidAt = DateTime.Now;
    static string PName(uint pid) {
        lock (PidNames) {
            if ((DateTime.Now - pidAt).TotalSeconds > 20 || PidNames.Count > 400) { PidNames.Clear(); pidAt = DateTime.Now; }
            string pn; if (PidNames.TryGetValue(pid, out pn)) return pn;
            try { pn = Process.GetProcessById((int)pid).ProcessName; } catch { pn = null; }
            if (pn != null) PidNames[pid] = pn;
            return pn;
        }
    }
    public static string[] Sessions() { return ListSessions(false); }
    public static string[] SessionsActive() { return ListSessions(true); }
    static string[] ListSessions(bool activeOnly) {
        var seen = new HashSet<string>(); var act = new List<string>(); var idle = new List<string>(); var actProc = new HashSet<string>();
        int self = Process.GetCurrentProcess().Id;
        try {
            IMMDeviceCollection col;
            if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return act.ToArray();
            int n; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d; if (col.Item(i, out d) != 0) continue;
                string did; d.GetId(out did);
                object o; Guid g = IID_SessMgr2;
                if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) continue;
                IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) != 0) continue;
                int m; en.GetCount(out m);
                for (int j = 0; j < m; j++) {
                    IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                    uint pid; s.GetProcessId(out pid); if (pid == 0 || pid == self) continue;
                    int st = 0; try { s.GetState(out st); } catch { }
                    if (st == 2) continue;   // expired
                    try {
                        string pn = PName(pid); if (pn == null || pn == "UnmusiqueAudio") continue;   // Unmusique's own engine
                        string key = pn.ToLowerInvariant() + "|" + did;
                        if (!seen.Add(key)) continue;
                        if (st == 1) { act.Add(pn + "|" + did); actProc.Add(pn.ToLowerInvariant()); } else idle.Add(pn + "|" + did);
                    } catch { }
                }
            }
        } catch { }
        if (activeOnly) return act.ToArray();
        foreach (var x in idle) { if (!actProc.Contains(x.Split('|')[0].ToLowerInvariant())) act.Add(x); }
        return act.ToArray();
    }

    public static string DefaultOutputId() {
        IMMDevice d;
        if (Enum().GetDefaultAudioEndpoint(eRender, 1, out d) != 0 || d == null) return "";
        string id; d.GetId(out id); return id ?? "";
    }

    // which programs are playing into a device right now (process names, lower case)
    public static string[] AppsOn(string deviceId) {
        var list = new List<string>();
        try {
            IMMDevice d; if (Enum().GetDevice(deviceId, out d) != 0) return list.ToArray();
            object o; Guid g = IID_SessMgr2;
            if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) return list.ToArray();
            var mgr = (IAudioSessionManager2)o;
            IAudioSessionEnumerator en; if (mgr.GetSessionEnumerator(out en) != 0) return list.ToArray();
            int n; en.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IAudioSessionControl2 s; if (en.GetSession(i, out s) != 0 || s == null) continue;
                uint pid; s.GetProcessId(out pid);
                if (pid == 0) continue;
                try { string pn0 = Process.GetProcessById((int)pid).ProcessName; if (pn0 != "UnmusiqueAudio") list.Add(pn0.ToLowerInvariant()); } catch { }
            }
        } catch { }
        return list.ToArray();
    }

    // an app's own volume, wherever it's playing (its cable included); -1 if it isn't playing anywhere
    static ISimpleAudioVolume FindAnywhere(string proc) {
        IMMDeviceCollection col;
        if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return null;
        int n; col.GetCount(out n);
        for (int i = 0; i < n; i++) {
            IMMDevice d; if (col.Item(i, out d) != 0) continue;
            object o; Guid g = IID_SessMgr2;
            if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) continue;
            IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) != 0) continue;
            int m; en.GetCount(out m);
            for (int j = 0; j < m; j++) {
                IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                uint pid; s.GetProcessId(out pid); if (pid == 0) continue;
                try { if (string.Equals(Process.GetProcessById((int)pid).ProcessName, proc, StringComparison.OrdinalIgnoreCase)) return (ISimpleAudioVolume)s; } catch { }
            }
        }
        return null;
    }
    public static float AppVolume(string proc) {
        try { var v = FindAnywhere(proc); if (v == null) return -1f; float l; v.GetMasterVolume(out l); return l; } catch { return -1f; }
    }
    // every sound stream the app has, on every device (Discord alone has several: voice, sounds, streams)
    public static bool SetAppVolume(string proc, float level) {
        bool any = false;
        try {
            IMMDeviceCollection col;
            if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return false;
            int n; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d; if (col.Item(i, out d) != 0) continue;
                object o; Guid g = IID_SessMgr2;
                if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) continue;
                IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) != 0) continue;
                int m; en.GetCount(out m);
                for (int j = 0; j < m; j++) {
                    IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                    uint pid; s.GetProcessId(out pid); if (pid == 0) continue;
                    string pn = PName(pid); if (pn == null) continue;
                    if (!string.Equals(pn, proc, StringComparison.OrdinalIgnoreCase)) continue;
                    try { Guid ctx = Guid.Empty; ((ISimpleAudioVolume)s).SetMasterVolume(level, ref ctx); any = true; } catch { }
                }
            }
        } catch { }
        return any;
    }

    // for the log when something sounds wrong: every output with its level, and every app playing on it with its own
    public static string Diag() {
        var sb = new System.Text.StringBuilder();
        try {
            IMMDeviceCollection col;
            if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return "";
            int n; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d; if (col.Item(i, out d) != 0) continue;
                float ep = 0f; object mo; Guid mg = typeof(IAudioMeterInformation).GUID;
                try { if (d.Activate(ref mg, CLSCTX_ALL, IntPtr.Zero, out mo) == 0) ((IAudioMeterInformation)mo).GetPeakValue(out ep); } catch { }
                sb.Append(" [" + NameOf(d) + " " + ep.ToString("0.00") + ":");
                object o; Guid g = IID_SessMgr2;
                if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) == 0) {
                    IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) == 0) {
                        int m; en.GetCount(out m);
                        for (int j = 0; j < m; j++) {
                            IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                            int st = 0; try { s.GetState(out st); } catch { }
                            if (st != 1) continue;
                            uint pid; s.GetProcessId(out pid);
                            float pk = 0f; try { ((IAudioMeterInformation)s).GetPeakValue(out pk); } catch { }
                            sb.Append(" " + (pid == 0 ? "system" : (PName(pid) ?? "?")) + "#" + pid + "=" + pk.ToString("0.00"));
                        }
                    }
                }
                sb.Append("]");
            }
        } catch (Exception ex) { sb.Append(" error " + ex.Message); }
        return sb.ToString();
    }
    // how loud each app is right now: "process|peak" for every app that's playing (loudest session per app)
    public static string[] AppPeaks() {
        var best = new Dictionary<string, float>(StringComparer.OrdinalIgnoreCase);
        try {
            IMMDeviceCollection col;
            if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return new string[0];
            int n; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d; if (col.Item(i, out d) != 0) continue;
                // the output's own level: apps that record what you hear (Discord's echo cancelling, Medal, OBS) show it as
                // their level too, so for them a level equal to the output's only counts when no other app explains it
                float ep = 0f; object mo; Guid mg = typeof(IAudioMeterInformation).GUID;
                try { if (d.Activate(ref mg, CLSCTX_ALL, IntPtr.Zero, out mo) == 0) ((IAudioMeterInformation)mo).GetPeakValue(out ep); } catch { }
                object o; Guid g = IID_SessMgr2;
                if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) continue;
                IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) != 0) continue;
                int m; en.GetCount(out m);
                var names = new List<string>(); var pks = new List<float>();
                for (int j = 0; j < m; j++) {
                    IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                    int st = 0; try { s.GetState(out st); } catch { }
                    if (st != 1) continue;
                    uint pid; s.GetProcessId(out pid); if (pid == 0) continue;
                    string pn = PName(pid); if (pn == null) continue;
                    float pk = 0f; try { ((IAudioMeterInformation)s).GetPeakValue(out pk); } catch { }
                    names.Add(pn); pks.Add(pk);
                }
                bool explained = false;   // a normal app is as loud as the whole output
                for (int k = 0; k < names.Count; k++) if (!Records(names[k]) && ep > 0.01f && Math.Abs(pks[k] - ep) < 0.015f) explained = true;
                for (int k = 0; k < names.Count; k++) {
                    float pk = pks[k];
                    if (Records(names[k]) && explained && Math.Abs(pk - ep) < 0.015f) pk = 0f;
                    float old; if (!best.TryGetValue(names[k], out old) || pk > old) best[names[k]] = pk;
                }
            }
        } catch { }
        var res = new List<string>();
        foreach (var kv in best) res.Add(kv.Key + "|" + kv.Value.ToString(System.Globalization.CultureInfo.InvariantCulture));
        return res.ToArray();
    }
    static bool Records(string pn) {
        string p = pn.ToLowerInvariant();
        return p.StartsWith("discord") || p.StartsWith("medal") || p.StartsWith("obs") || p.StartsWith("streamlabs") || p == "nvcontainer" || p.StartsWith("teams") || p == "ms-teams" || p == "zoom" || p == "slack" || p.StartsWith("skype");
    }
    // ---- keep-alive: a silent stream held open on each cable so its clock never idles. WASAPI loopback only delivers
    // audio while something is rendering to the endpoint; without this, when a paused app resumes there's a gap while the
    // capture wakes up. A whisper-quiet render keeps the cable awake so capture (here or in the engine) flows instantly.
    static readonly object kaLock = new object();
    static readonly Dictionary<string, Thread> kaThreads = new Dictionary<string, Thread>();
    static readonly HashSet<string> kaWant = new HashSet<string>();
    public static void KeepAlive(string[] cableIds) {
        lock (kaLock) {
            kaWant.Clear(); if (cableIds != null) foreach (var id in cableIds) if (!string.IsNullOrEmpty(id)) kaWant.Add(id);
            foreach (var id in new List<string>(kaWant)) {
                if (!kaThreads.ContainsKey(id)) {
                    string cid = id;
                    var t = new Thread(() => KeepAliveRun(cid)) { IsBackground = true, Name = "Unmusique keep-alive" };
                    kaThreads[id] = t; t.Start();
                }
            }
        }
    }
    static bool KaWanted(string id) { lock (kaLock) return kaWant.Contains(id); }
    static void KeepAliveRun(string id) {
        while (KaWanted(id)) {
            try {
                var en = Enum();
                IMMDevice dev; if (en.GetDevice(id, out dev) != 0 || dev == null) { Thread.Sleep(1000); continue; }
                object o; Guid g = IID_IAudioClient;
                if (dev.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) { Thread.Sleep(1000); continue; }
                var ac = (IAudioClient)o;
                IntPtr fmt; if (ac.GetMixFormat(out fmt) != 0) { Thread.Sleep(1000); continue; }
                int kaTag = Marshal.ReadInt16(fmt, 0), kaCh = Marshal.ReadInt16(fmt, 2), kaBits = Marshal.ReadInt16(fmt, 14);
                bool kaFloat = kaTag == 3 || (kaTag == unchecked((short)0xFFFE) && kaBits == 32 && new Guid(ReadBytes(fmt, 24, 16)) == FLOAT_SUB);
                if (ac.Initialize(SHARED, 0, 2000000, 0, fmt, IntPtr.Zero) != 0) { Marshal.FreeCoTaskMem(fmt); Thread.Sleep(1000); continue; }
                Marshal.FreeCoTaskMem(fmt);
                uint frames; ac.GetBufferSize(out frames);
                g = IID_Render; if (ac.GetService(ref g, out o) != 0) { Thread.Sleep(1000); continue; }
                var ren = (IAudioRenderClient)o;
                ac.Start();
                try {
                    while (KaWanted(id)) {
                        uint pad; if (ac.GetCurrentPadding(out pad) != 0) break;
                        int can = (int)(frames - pad);
                        if (can > 0) {
                            IntPtr buf; if (ren.GetBuffer((uint)can, out buf) != 0) break;
                            // a whisper (about -90 dB): below hearing, but a real signal so the virtual cable's clock
                            // keeps running and capture never has to cold-start when the music comes back
                            int n = can * kaCh;
                            // ~ -90 dB, alternating sign so it's a tiny inaudible dither, never silent, never DC
                            if (kaFloat) { int pos = 0x37fba882, neg = unchecked((int)0xb7fba882); for (int i = 0; i < n; i++) Marshal.WriteInt32(buf, i * 4, (i & 1) == 0 ? pos : neg); }
                            else if (kaBits == 16) for (int i = 0; i < n; i++) Marshal.WriteInt16(buf, i * 2, (short)((i & 1) == 0 ? 1 : -1));
                            else for (int i = 0; i < n * (kaBits / 8); i++) Marshal.WriteByte(buf, i, 0);
                            ren.ReleaseBuffer((uint)can, 0);
                        }
                        Thread.Sleep(100);
                    }
                } finally { try { ac.Stop(); } catch { } try { Marshal.ReleaseComObject(ren); Marshal.ReleaseComObject(ac); } catch { } }
            } catch { Thread.Sleep(1000); }
        }
        lock (kaLock) { kaThreads.Remove(id); }
    }

    // the level of one output (your speakers), for the visualizer and Master's meter
    static IAudioMeterInformation epMeter; static string epId = ""; static DateTime epAt = DateTime.MinValue;
    public static float OutputPeak(string id) {
        try {
            if (epMeter == null || epId != id || (DateTime.Now - epAt).TotalSeconds > 3) {
                epMeter = null; epId = id; epAt = DateTime.Now;
                IMMDevice d; if (Enum().GetDevice(id, out d) == 0 && d != null) {
                    object mo; Guid g = typeof(IAudioMeterInformation).GUID;
                    if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out mo) == 0) epMeter = (IAudioMeterInformation)mo;
                }
            }
            float p = 0f; if (epMeter != null) epMeter.GetPeakValue(out p); return p;
        } catch { epMeter = null; return 0f; }
    }

    // ---------------------------------------------------------------- the EQ (same filters as Equalizer APO's)
    class Coefs { public double[] b0, b1, b2, a1, a2; public int n; public float gain; }
    static Coefs MakeCoefs(double fs, double[] freqs, double[] gainsDb, double q, double preampDb, double shelfFc, double shelfDb) {
        var c = new Coefs(); var b0 = new List<double>(); var b1 = new List<double>(); var b2 = new List<double>(); var a1 = new List<double>(); var a2 = new List<double>();
        for (int i = 0; i < freqs.Length; i++) {
            if (Math.Abs(gainsDb[i]) < 0.01 || freqs[i] >= fs / 2) continue;
            double A = Math.Pow(10, gainsDb[i] / 40), w = 2 * Math.PI * freqs[i] / fs, al = Math.Sin(w) / (2 * q), cs = Math.Cos(w);
            double a0 = 1 + al / A;
            b0.Add((1 + al * A) / a0); b1.Add((-2 * cs) / a0); b2.Add((1 - al * A) / a0); a1.Add((-2 * cs) / a0); a2.Add((1 - al / A) / a0);
        }
        if (Math.Abs(shelfDb) >= 0.01) {
            double A = Math.Pow(10, shelfDb / 40), w = 2 * Math.PI * shelfFc / fs, cs = Math.Cos(w), al = Math.Sin(w) / 2 * Math.Sqrt(2), sq = 2 * Math.Sqrt(A) * al;
            double a0 = (A + 1) + (A - 1) * cs + sq;
            b0.Add(A * ((A + 1) - (A - 1) * cs + sq) / a0); b1.Add(2 * A * ((A - 1) - (A + 1) * cs) / a0); b2.Add(A * ((A + 1) - (A - 1) * cs - sq) / a0);
            a1.Add(-2 * ((A - 1) + (A + 1) * cs) / a0); a2.Add(((A + 1) + (A - 1) * cs - sq) / a0);
        }
        c.b0 = b0.ToArray(); c.b1 = b1.ToArray(); c.b2 = b2.ToArray(); c.a1 = a1.ToArray(); c.a2 = a2.ToArray(); c.n = c.b0.Length;
        c.gain = (float)Math.Pow(10, preampDb / 20);
        return c;
    }

    // ---------------------------------------------------------------- one app's path: its cable -> EQ -> speakers
    class Route {
        public string Name, CableId, OutId = "";
        public bool Loopback = true;
        public volatile float Level = 1f, Peak;
        public volatile string Status = "starting";
        public volatile bool Stop;
        public Thread T;
        public double[] Freqs = new double[0], Gains = new double[0];
        public double Q = 1.41, Pre, ShelfFc = 105, ShelfDb;
        public volatile int Version;
        public int ExclFails;           // the mic's exclusive path failed this often (2 = use the normal one)
        public volatile bool Exclusive; // the mic is going into its cable privately (screen shares can't pick it up)
    }
    static readonly Dictionary<string, Route> Routes = new Dictionary<string, Route>();

    public static void SetEq(string name, double[] freqs, double[] gainsDb, double q, double preampDb, double shelfFc, double shelfDb) {
        lock (Routes) {
            Route r; if (!Routes.TryGetValue(name, out r)) return;
            r.Freqs = (double[])freqs.Clone(); r.Gains = (double[])gainsDb.Clone(); r.Q = q; r.Pre = preampDb; r.ShelfFc = shelfFc; r.ShelfDb = shelfDb;
            r.Version++;
        }
    }
    public static string Status(string name) { lock (Routes) { Route r; return Routes.TryGetValue(name, out r) ? r.Status : "off"; } }
    public static bool IsOn(string name) { lock (Routes) { return Routes.ContainsKey(name); } }
    public static string[] Names() { lock (Routes) { return new List<string>(Routes.Keys).ToArray(); } }

    // ---------------------------------------------------------------- running the channel paths inside Discord's family
    // Discord's stream records every program's sound except Discord's own (Discord and the programs it started). A small
    // Unmusique sound engine started as one of Discord's own programs plays the channel paths, so the stream hears
    // each app once (from the app itself) and never Unmusique's copy.
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, ref PBI info, int size, out int ret);
    [StructLayout(LayoutKind.Sequential)] struct PBI { public IntPtr Reserved1; public IntPtr PebBaseAddress; public IntPtr Reserved2_0; public IntPtr Reserved2_1; public IntPtr UniqueProcessId; public IntPtr InheritedFromUniqueProcessId; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    static int ParentOf(int pid) {
        IntPtr h = OpenProcess(0x1000 /* query limited */, false, pid); if (h == IntPtr.Zero) return 0;
        try { var pbi = new PBI(); int ret; if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PBI)), out ret) != 0) return 0; return pbi.InheritedFromUniqueProcessId.ToInt32(); }
        finally { CloseHandle(h); }
    }
    // Discord's main program (the one no other Discord program started), or 0 if Discord isn't running
    public static int DiscordRootPid() {
        var ids = new HashSet<int>(); var all = new List<Process>();
        foreach (var nm in new[] { "Discord", "DiscordPTB", "DiscordCanary" }) foreach (var p in Process.GetProcessesByName(nm)) { ids.Add(p.Id); all.Add(p); }
        foreach (var p in all) { int par = ParentOf(p.Id); if (par != 0 && !ids.Contains(par)) return p.Id; }
        return all.Count > 0 ? all[0].Id : 0;
    }
    // the Discord program that plays / records sound (its voice), or 0
    public static int DiscordAudioPid() {
        try {
            IMMDeviceCollection col;
            if (Enum().EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, out col) != 0) return 0;
            int n; col.GetCount(out n);
            for (int i = 0; i < n; i++) {
                IMMDevice d; if (col.Item(i, out d) != 0) continue;
                object o; Guid g = IID_SessMgr2;
                if (d.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) continue;
                IAudioSessionEnumerator en; if (((IAudioSessionManager2)o).GetSessionEnumerator(out en) != 0) continue;
                int m; en.GetCount(out m);
                for (int j = 0; j < m; j++) {
                    IAudioSessionControl2 s; if (en.GetSession(j, out s) != 0 || s == null) continue;
                    uint pid; s.GetProcessId(out pid); if (pid == 0) continue;
                    string pn = PName(pid); if (pn != null && pn.StartsWith("Discord", StringComparison.OrdinalIgnoreCase)) return (int)pid;
                }
            }
        } catch { }
        return 0;
    }
    public static string ProcTree(string name) {
        var sb = new System.Text.StringBuilder();
        foreach (var p in Process.GetProcessesByName(name)) sb.Append(p.Id + "<" + ParentOf(p.Id) + " ");
        return sb.ToString().Trim();
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct STARTUPINFOEX { public STARTUPINFO si; public IntPtr attrs; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct STARTUPINFO {
        public int cb; public string r1, desktop, title; public int x, y, w, h, cx, cy, fill, flags; public short show, r2; public IntPtr r3, hin, hout, herr;
    }
    [StructLayout(LayoutKind.Sequential)] struct PROCINFO { public IntPtr hProcess, hThread; public int pid, tid; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool UpdateProcThreadAttribute(IntPtr list, int flags, IntPtr attr, IntPtr value, IntPtr size, IntPtr prev, IntPtr retSize);
    [DllImport("kernel32.dll")] static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessW(string app, System.Text.StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, int flags, IntPtr env, string dir, ref STARTUPINFOEX si, out PROCINFO pi);
    // starts exe as a program of parentPid (so it belongs to that program's family). Returns its id, or "error ..."
    public static string LaunchUnder(int parentPid, string exe, string args) {
        IntPtr hp = OpenProcess(0x0080 /* create process */, false, parentPid);
        if (hp == IntPtr.Zero) return "error open " + Marshal.GetLastWin32Error();
        IntPtr list = IntPtr.Zero, val = IntPtr.Zero;
        try {
            IntPtr size = IntPtr.Zero; InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            list = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) return "error attrs " + Marshal.GetLastWin32Error();
            val = Marshal.AllocHGlobal(IntPtr.Size); Marshal.WriteIntPtr(val, hp);
            if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x00020000 /* parent process */, val, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero)) return "error parent " + Marshal.GetLastWin32Error();
            var si = new STARTUPINFOEX(); si.si.cb = Marshal.SizeOf(typeof(STARTUPINFOEX)); si.attrs = list;
            PROCINFO pi;
            var cmd = new System.Text.StringBuilder("\"" + exe + "\" " + args);
            if (!CreateProcessW(exe, cmd, IntPtr.Zero, IntPtr.Zero, false, 0x00080000 /* extended startup info */ | 0x08000000 /* no window */, IntPtr.Zero, System.IO.Path.GetDirectoryName(exe), ref si, out pi))
                return "error start " + Marshal.GetLastWin32Error();
            CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
            return pi.pid.ToString();
        } finally {
            if (list != IntPtr.Zero) { DeleteProcThreadAttributeList(list); Marshal.FreeHGlobal(list); }
            if (val != IntPtr.Zero) Marshal.FreeHGlobal(val);
            CloseHandle(hp);
        }
    }

    // volume 0..1 and mute for a route (smoothly applied, no clicks)
    public static void SetLevel(string name, double vol, bool mute) {
        lock (Routes) { Route r; if (Routes.TryGetValue(name, out r)) r.Level = mute ? 0f : (float)Math.Max(0, Math.Min(1, vol)); }
    }
    // how loud a route is right now (0..1), for the channel meters
    public static float Peak(string name) { lock (Routes) { Route r; return Routes.TryGetValue(name, out r) ? r.Peak : 0f; } }
    public static bool IsExclusive(string name) { lock (Routes) { Route r; return Routes.TryGetValue(name, out r) && r.Exclusive; } }
    public static void Start(string name, string cableId) { Start(name, cableId, "", true); }
    // srcId: a playback device to listen to (loopback = true) or a recording device (loopback = false).
    // outId: where to play it ("" = the default output).
    public static void Start(string name, string srcId, string outId, bool loopback) {
        Stop(name);
        var r = new Route { Name = name, CableId = srcId, OutId = outId ?? "", Loopback = loopback };
        lock (Routes) { Routes[name] = r; }
        r.T = new Thread(() => Run(r)) { IsBackground = true, Name = "Unmusique route " + name, Priority = ThreadPriority.Highest };
        r.T.SetApartmentState(ApartmentState.MTA);
        r.T.Start();
    }
    public static void Stop(string name) {
        Route r = null;
        lock (Routes) { if (Routes.TryGetValue(name, out r)) Routes.Remove(name); }
        if (r != null) { r.Stop = true; try { r.T.Join(800); } catch { } }
    }
    public static void StopAll() {
        List<string> names; lock (Routes) { names = new List<string>(Routes.Keys); }
        foreach (var n in names) Stop(n);
    }

    [DllImport("avrt.dll", CharSet = CharSet.Unicode)] static extern IntPtr AvSetMmThreadCharacteristics(string task, ref uint index);
    [DllImport("avrt.dll")] static extern bool AvRevertMmThreadCharacteristics(IntPtr h);
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);
    static void Run(Route r) {
        // audio threads get Windows' "Pro Audio" scheduling and a 1 ms timer, so nothing else on the PC can starve them
        // (a starved path plays gaps, which a friend hears as crackling)
        IntPtr mm = IntPtr.Zero; uint mmIdx = 0;
        try { mm = AvSetMmThreadCharacteristics("Pro Audio", ref mmIdx); } catch { }
        // Game and Chat run tight (games and voices must line up with what you see): a 1 ms timer while they run
        // (the mic gets the 1 ms timer too, but keeps a roomier ~50 ms queue: voices must never crackle)
        bool fast = r.Name == "Game" || r.Name == "Chat" || r.Name == "Mic";
        if (fast) { try { timeBeginPeriod(1); } catch { } }
        try { RunLoop(r); }
        finally { if (fast) { try { timeEndPeriod(1); } catch { } } try { if (mm != IntPtr.Zero) AvRevertMmThreadCharacteristics(mm); } catch { } }
    }
    static void RunLoop(Route r) {
        while (!r.Stop) {
            try { Pump(r); }
            catch (Exception ex) { r.Status = "error: " + ex.Message; }
            // a hiccup (device resumed, brief glitch) shouldn't cost seconds of silence: come back almost at once
            for (int i = 0; i < 3 && !r.Stop; i++) Thread.Sleep(80);
        }
        r.Status = "off";
    }

    static void Pump(Route r) {
        var en = Enum();
        IMMDevice cable; if (en.GetDevice(r.CableId, out cable) != 0 || cable == null) { r.Status = "cable missing"; return; }
        IMMDevice spk;
        if (r.OutId != "") { if (en.GetDevice(r.OutId, out spk) != 0 || spk == null) { r.Status = "output missing"; return; } }
        else if (en.GetDefaultAudioEndpoint(eRender, 1, out spk) != 0 || spk == null) { r.Status = "no speakers"; return; }
        string spkId; spk.GetId(out spkId);
        if (spkId == r.CableId) { r.Status = "cable is the default output"; return; }

        object o; Guid g = IID_IAudioClient;
        bool fast = r.Name == "Game" || r.Name == "Chat";
        // the mic goes into its cable in exclusive mode when the cable allows it: that skips Windows' mixer, so a
        // screen share's "system audio" can't record your voice a second time (only the voice chat carries it)
        IAudioClient outC = null; IntPtr exFmt = IntPtr.Zero; int outKind = -1;   // 0 float32, 1 int16, 2 int32, 3 int24
        r.Exclusive = false;
        if (r.Name == "Mic" && !r.Loopback && r.ExclFails < 2) {
            try { outC = OpenExclusive(spk, out exFmt, out outKind); } catch { outC = null; }
            if (outC == null) { r.ExclFails = 2; if (exFmt != IntPtr.Zero) { Marshal.FreeHGlobal(exFmt); exFmt = IntPtr.Zero; } }
        }

        IAudioClient capC; IAudioCaptureClient cap; IAudioRenderClient ren; uint outFrames;
        int tag, ch, rate, bits; bool isFloat;
        try {
        Marshal.ThrowExceptionForHR(cable.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o));
        capC = (IAudioClient)o;
        IntPtr fmt; bool ownFmt = false;
        if (outC != null) { fmt = exFmt; ownFmt = true; }   // take the mic in the cable's own rate / channels, as float
        else Marshal.ThrowExceptionForHR(capC.GetMixFormat(out fmt));
        tag = Marshal.ReadInt16(fmt, 0); ch = Marshal.ReadInt16(fmt, 2); rate = Marshal.ReadInt32(fmt, 4); bits = Marshal.ReadInt16(fmt, 14);
        isFloat = tag == 3 || (tag == unchecked((short)0xFFFE) && bits == 32 && new Guid(ReadBytes(fmt, 24, 16)) == FLOAT_SUB);
        IntPtr capFmt = fmt;
        if (outC != null) { capFmt = MakeFormat(rate, ch, 0); isFloat = true; }
        if (!isFloat && bits != 16) { r.Status = "unsupported cable format"; FreeFmt(fmt, ownFmt); return; }
        Marshal.ThrowExceptionForHR(capC.Initialize(SHARED, (r.Loopback ? LOOPBACK : 0) | (outC != null ? AUTOCONVERT | SRC_QUALITY : 0), 2000000, 0, capFmt, IntPtr.Zero));
        if (capFmt != fmt) Marshal.FreeHGlobal(capFmt);
        g = IID_Capture; Marshal.ThrowExceptionForHR(capC.GetService(ref g, out o));
        cap = (IAudioCaptureClient)o;

        if (outC == null) {
            g = IID_IAudioClient;
            Marshal.ThrowExceptionForHR(spk.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o));
            outC = (IAudioClient)o;
            // the speakers take the cable's format; Windows converts rate / channels if they differ
            Marshal.ThrowExceptionForHR(outC.Initialize(SHARED, AUTOCONVERT | SRC_QUALITY, fast ? 400000 : 1000000, 0, fmt, IntPtr.Zero));
            outKind = isFloat ? 0 : 1;
        } else { r.Exclusive = true; }
        outC.GetBufferSize(out outFrames);
        g = IID_Render; Marshal.ThrowExceptionForHR(outC.GetService(ref g, out o));
        ren = (IAudioRenderClient)o;
        FreeFmt(fmt, ownFmt);
        } catch {
            // let go of the cable straight away (a held exclusive cable would block the next try), then use the normal path
            if (outC != null) { if (r.Name == "Mic") r.ExclFails = 2; try { Marshal.ReleaseComObject(outC); } catch { } }
            r.Exclusive = false;
            throw;
        }

        // filter state per band per channel
        Coefs cf = null; int seen = -1;
        double[,] z1 = null, z2 = null;
        var ring = new float[rate * ch];            // 1 s
        int rHead = 0, rCount = 0;
        int lowWater = rate * ch * (fast ? 8 : 30) / 1000, highWater = rate * ch * (fast ? 120 : 250) / 1000;
        // the two devices' clocks never run at exactly the same speed: keep about 40 ms queued by quietly adding or
        // skipping a single frame now and then, instead of letting it run dry (gaps) or dropping big chunks (clicks)
        // low-latency channels keep ~15 ms queued, the rest ~50 ms
        int tgtF = rate * (fast ? 15 : 50) / 1000, hiF = rate * (fast ? 30 : 85) / 1000, loF = rate * (fast ? 7 : 25) / 1000;
        float[] tmp = new float[0];
        bool started = false, startNow = false;
        float lvl = r.Level, peak = 0f;

        capC.Start();
        r.Status = "running";
        try {
            while (!r.Stop) {
                if (r.Version != seen) {
                    lock (Routes) { seen = r.Version; cf = MakeCoefs(rate, r.Freqs, r.Gains, r.Q, r.Pre, r.ShelfFc, r.ShelfDb); }
                    if (z1 == null || z1.GetLength(0) != cf.n) { z1 = new double[Math.Max(1, cf.n), ch]; z2 = new double[Math.Max(1, cf.n), ch]; }
                }
                // 1) take everything the cable has
                uint pk; Marshal.ThrowExceptionForHR(cap.GetNextPacketSize(out pk));
                while (pk > 0) {
                    IntPtr data; uint frames, flags; ulong dp, qp;
                    Marshal.ThrowExceptionForHR(cap.GetBuffer(out data, out frames, out flags, out dp, out qp));
                    int n = (int)frames * ch;
                    if (tmp.Length < n) tmp = new float[n];
                    if ((flags & 2) != 0) Array.Clear(tmp, 0, n);
                    else if (isFloat) Marshal.Copy(data, tmp, 0, n);
                    else { for (int i = 0; i < n; i++) tmp[i] = Marshal.ReadInt16(data, i * 2) / 32768f; }
                    cap.ReleaseBuffer(frames);
                    // 2) EQ it, at the channel's volume (a silent packet needs no work: it stays silence)
                    float tgt = r.Level;
                    bool silent = (flags & 2) != 0;
                    if (silent) { lvl = tgt; }
                    else
                    for (int f = 0; f < (int)frames; f++) {
                        lvl += (tgt - lvl) * 0.002f;
                        for (int c = 0; c < ch; c++) {
                            double x = tmp[f * ch + c] * cf.gain * lvl;
                            for (int b = 0; b < cf.n; b++) {
                                double y = cf.b0[b] * x + z1[b, c];
                                z1[b, c] = cf.b1[b] * x - cf.a1[b] * y + z2[b, c];
                                z2[b, c] = cf.b2[b] * x - cf.a2[b] * y;
                                x = y;
                            }
                            // gentle limiter so boosts don't crackle
                            double ax = Math.Abs(x);
                            if (ax > 0.9) x = Math.Sign(x) * (0.9 + 0.1 * Math.Tanh((ax - 0.9) / 0.1));
                            tmp[f * ch + c] = (float)x;
                            float ap = (float)Math.Abs(x); if (ap > peak) peak = ap;
                        }
                    }
                    r.Peak = peak; peak *= 0.6f;
                    // 3) queue it for the speakers (keep the delay short: drop the oldest if it piles up)
                    for (int i = 0; i < n; i++) {
                        ring[(rHead + rCount) % ring.Length] = tmp[i];
                        if (rCount < ring.Length) rCount++; else rHead = (rHead + 1) % ring.Length;
                    }
                    if (rCount > highWater) { int drop = rCount - lowWater; drop -= drop % ch; rHead = (rHead + drop) % ring.Length; rCount -= drop; }
                    Marshal.ThrowExceptionForHR(cap.GetNextPacketSize(out pk));
                }
                // 4) feed the speakers
                // start once there's enough queued; the first chunk is written before it plays (exclusive paths need that)
                if (!started && rCount >= lowWater) { started = true; startNow = true; }
                if (started) {
                    uint pad; Marshal.ThrowExceptionForHR(outC.GetCurrentPadding(out pad));
                    int fill = rCount / ch + (int)pad;
                    if (fill > hiF && rCount >= ch * 2) { rHead = (rHead + ch) % ring.Length; rCount -= ch; }
                    else if (fill < loF && rCount >= ch && rCount + ch <= ring.Length) {
                        int at = (rHead - ch + ring.Length) % ring.Length;
                        for (int c = 0; c < ch; c++) ring[(at + c) % ring.Length] = ring[(rHead + c) % ring.Length];
                        rHead = at; rCount += ch;
                    }
                    // hold back what's beyond the target, so the speakers' buffer stays near 40 ms rather than full
                    int room = (int)(outFrames - pad), have = rCount / ch, w = Math.Min(room, have);
                    int over = (int)pad + w - tgtF; if (over > 0) w = Math.Max(0, w - over);
                    if (w > 0) {
                        IntPtr buf; Marshal.ThrowExceptionForHR(ren.GetBuffer((uint)w, out buf));
                        int n = w * ch;
                        if (tmp.Length < n) tmp = new float[n];
                        for (int i = 0; i < n; i++) { tmp[i] = ring[rHead]; rHead = (rHead + 1) % ring.Length; }
                        rCount -= n;
                        WriteOut(buf, tmp, n, outKind);
                        ren.ReleaseBuffer((uint)w, 0);
                    }
                    if (startNow) { startNow = false; Marshal.ThrowExceptionForHR(outC.Start()); }
                }
                Thread.Sleep(fast ? 2 : 10);   // tight channels check often; the others ~100 times a second (cheap)
                if (pk == 0) r.Peak *= 0.9f;
                // following the default output and it changed (e.g. headphones plugged in): rebuild
                IMMDevice now; if (r.OutId == "" && en.GetDefaultAudioEndpoint(eRender, 1, out now) == 0 && now != null) {
                    string nid; now.GetId(out nid);
                    if (nid != spkId) { r.Status = "switching output"; break; }
                }
            }
        } catch { if (r.Exclusive) r.ExclFails++; throw; }
        finally {
            r.Exclusive = false;
            try { capC.Stop(); } catch { }
            try { outC.Stop(); } catch { }
            try { Marshal.ReleaseComObject(ren); Marshal.ReleaseComObject(outC); Marshal.ReleaseComObject(cap); Marshal.ReleaseComObject(capC); } catch { }
        }
    }

    // ---- the mic's private path into its cable
    static void WriteOut(IntPtr buf, float[] src, int n, int kind) {
        if (kind == 0) { Marshal.Copy(src, 0, buf, n); return; }
        for (int i = 0; i < n; i++) {
            double v = Math.Max(-1.0, Math.Min(1.0, src[i]));
            if (kind == 1) Marshal.WriteInt16(buf, i * 2, (short)Math.Round(v * 32767));
            else if (kind == 2) Marshal.WriteInt32(buf, i * 4, (int)Math.Round(v * 2147483647.0));
            else { int s = (int)Math.Round(v * 8388607); Marshal.WriteByte(buf, i * 3, (byte)s); Marshal.WriteByte(buf, i * 3 + 1, (byte)(s >> 8)); Marshal.WriteByte(buf, i * 3 + 2, (byte)(s >> 16)); }
        }
    }
    static void FreeFmt(IntPtr f, bool own) { if (f == IntPtr.Zero) return; if (own) Marshal.FreeHGlobal(f); else Marshal.FreeCoTaskMem(f); }
    // a WAVEFORMATEXTENSIBLE: kind 0 float32, 1 int16, 2 int32 (24 bits used), 3 packed int24
    static IntPtr MakeFormat(int rate, int ch, int kind) {
        int bits = kind == 1 ? 16 : kind == 3 ? 24 : 32, valid = kind == 2 ? 24 : bits, align = ch * bits / 8;
        IntPtr f = Marshal.AllocHGlobal(40);
        Marshal.WriteInt16(f, 0, unchecked((short)0xFFFE)); Marshal.WriteInt16(f, 2, (short)ch); Marshal.WriteInt32(f, 4, rate);
        Marshal.WriteInt32(f, 8, rate * align); Marshal.WriteInt16(f, 12, (short)align); Marshal.WriteInt16(f, 14, (short)bits);
        Marshal.WriteInt16(f, 16, 22); Marshal.WriteInt16(f, 18, (short)valid); Marshal.WriteInt32(f, 20, ch == 1 ? 4 : ch == 2 ? 3 : 0);
        byte[] sub = (kind == 0 ? FLOAT_SUB : PCM_SUB).ToByteArray(); Marshal.Copy(sub, 0, new IntPtr(f.ToInt64() + 24), 16);
        return f;
    }
    static Guid PCM_SUB = new Guid("00000001-0000-0010-8000-00aa00389b71");
    // opens the cable for the mic alone. Returns null if the cable doesn't allow it (then the normal shared path is used).
    // fmtOut: the format chosen (the caller frees it); kind: how samples are written
    static IAudioClient OpenExclusive(IMMDevice dev, out IntPtr fmtOut, out int kind) {
        fmtOut = IntPtr.Zero; kind = -1;
        object o; Guid g = IID_IAudioClient;
        if (dev.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) return null;
        var ac = (IAudioClient)o;
        int mixRate = 48000, mixCh = 2;
        IntPtr mf; if (ac.GetMixFormat(out mf) == 0 && mf != IntPtr.Zero) { mixCh = Marshal.ReadInt16(mf, 2); mixRate = Marshal.ReadInt32(mf, 4); Marshal.FreeCoTaskMem(mf); }
        int[] rates = { mixRate, 48000, 44100 }; int[] chans = { mixCh, 2, 1 }; int[] kinds = { 0, 2, 3, 1 };
        IntPtr pick = IntPtr.Zero;
        foreach (int rt in rates) { foreach (int cc in chans) { foreach (int k in kinds) {
            if (cc < 1 || cc > 8) continue;
            IntPtr f = MakeFormat(rt, cc, k); IntPtr closest;
            if (ac.IsFormatSupported(1 /* exclusive */, f, out closest) == 0) { pick = f; kind = k; break; }
            Marshal.FreeHGlobal(f);
        } if (pick != IntPtr.Zero) break; } if (pick != IntPtr.Zero) break; }
        if (pick == IntPtr.Zero) { Marshal.ReleaseComObject(ac); return null; }
        long def, min; if (ac.GetDevicePeriod(out def, out min) != 0 || def <= 0) def = 100000;
        long dur = Math.Max(def * 4, 400000);
        int hr = ac.Initialize(1, 0, dur, def, pick, IntPtr.Zero);
        if (hr == unchecked((int)0x88890019)) {   // buffer size not aligned: use the size the driver wants
            uint fr; ac.GetBufferSize(out fr); Marshal.ReleaseComObject(ac);
            int rt = Marshal.ReadInt32(pick, 4);
            dur = (long)(10000000.0 * fr / rt + 0.5);
            if (dev.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out o) != 0) { Marshal.FreeHGlobal(pick); return null; }
            ac = (IAudioClient)o;
            hr = ac.Initialize(1, 0, dur, dur, pick, IntPtr.Zero);
        }
        if (hr != 0) { Marshal.ReleaseComObject(ac); Marshal.FreeHGlobal(pick); return null; }
        fmtOut = pick; return ac;
    }

    // ---- Discord sending video (going live, screen share or camera): its processes use the graphics card's video encoder.
    // 1 = live, 0 = not, -1 = can't tell on this PC
    static Dictionary<string, long> encLast = new Dictionary<string, long>();
    public static int DiscordLive() {
        try {
            var pids = new HashSet<string>();
            foreach (var nm in new[] { "Discord", "DiscordPTB", "DiscordCanary", "DiscordDevelopment" })
                foreach (var p in Process.GetProcessesByName(nm)) pids.Add("pid_" + p.Id + "_");
            if (pids.Count == 0) { encLast.Clear(); return 0; }
            var cat = new PerformanceCounterCategory("GPU Engine");
            var now = new Dictionary<string, long>(); bool live = false;
            foreach (var inst in cat.GetInstanceNames()) {
                if (inst.IndexOf("engtype_VideoEncode", StringComparison.OrdinalIgnoreCase) < 0) continue;
                int u = inst.IndexOf('_', 4); if (u < 0 || !pids.Contains(inst.Substring(0, u + 1))) continue;
                try {
                    using (var pc = new PerformanceCounter("GPU Engine", "Running Time", inst, true)) {
                        long v = pc.RawValue; now[inst] = v;
                        long old; if (encLast.TryGetValue(inst, out old) && v - old > 100000) live = true;   // > 10 ms of encoding since last look
                    }
                } catch { }
            }
            encLast = now;
            return live ? 1 : 0;
        } catch { return -1; }
    }

    static byte[] ReadBytes(IntPtr p, int off, int len) { var b = new byte[len]; Marshal.Copy(new IntPtr(p.ToInt64() + off), b, 0, len); return b; }
}

// ---- the link to the sound engine (Unmusique's side): two one-way pipes, commands out and the engine's state back
public static class UmEngineLink {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateNamedPipeW(string name, int openMode, int pipeMode, int maxInst, int outBuf, int inBuf, int timeout, IntPtr sa);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ConnectNamedPipe(IntPtr h, IntPtr ov);
    static System.IO.StreamWriter wr; static Thread th;
    static readonly Dictionary<string, string[]> state = new Dictionary<string, string[]>();
    static readonly HashSet<string> started = new HashSet<string>();
    public static volatile bool Alive, Opened;
    public static volatile string Error = "";
    public static int EnginePid;
    // opens the pipes and waits (in the background) for the engine to connect
    public static void Open(string name) {
        Close();
        Error = ""; Opened = true;
        IntPtr hc = CreateNamedPipeW(@"\\.\pipe\" + name + "-cmd", 2 /* outbound */, 0, 1, 65536, 65536, 0, IntPtr.Zero);
        IntPtr hs = CreateNamedPipeW(@"\\.\pipe\" + name + "-st", 1 /* inbound */, 0, 1, 65536, 65536, 0, IntPtr.Zero);
        if (hc == new IntPtr(-1) || hs == new IntPtr(-1)) { Error = "pipe " + Marshal.GetLastWin32Error(); Opened = false; return; }
        th = new Thread(() => {
            try {
                ConnectNamedPipe(hc, IntPtr.Zero); ConnectNamedPipe(hs, IntPtr.Zero);
                var fc = new System.IO.FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(hc, true), System.IO.FileAccess.Write, 4096, false);
                var fs = new System.IO.FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(hs, true), System.IO.FileAccess.Read, 4096, false);
                lock (state) { wr = new System.IO.StreamWriter(fc, new System.Text.UTF8Encoding(false)); wr.AutoFlush = true; }
                Alive = true;
                var rd = new System.IO.StreamReader(fs, System.Text.Encoding.UTF8);
                string ln;
                while ((ln = rd.ReadLine()) != null) {
                    if (!ln.StartsWith("state\t")) continue;
                    var fresh = new Dictionary<string, string[]>();
                    foreach (var part in ln.Substring(6).Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries)) {
                        var f = part.Split('|'); if (f.Length >= 4) fresh[f[0]] = f;
                    }
                    lock (state) { state.Clear(); foreach (var kv in fresh) state[kv.Key] = kv.Value; }
                }
            } catch (Exception ex) { Error = ex.Message; }
            Alive = false;
        }) { IsBackground = true, Name = "Unmusique engine link" };
        th.Start();
    }
    public static void Close() {
        Alive = false; Opened = false;
        lock (state) { try { if (wr != null) { wr.WriteLine("quit"); wr.Dispose(); } } catch { } wr = null; state.Clear(); started.Clear(); }
    }
    static bool Send(string line) {
        lock (state) {
            if (!Alive || wr == null) return false;
            try { wr.WriteLine(line); return true; } catch (Exception ex) { Error = ex.Message; Alive = false; return false; }
        }
    }
    static string N(double v) { return v.ToString("R", System.Globalization.CultureInfo.InvariantCulture); }
    public static void Start(string name, string src, string dst, bool loop) { if (Send("start\t" + name + "\t" + src + "\t" + (dst ?? "") + "\t" + (loop ? "1" : "0"))) lock (state) started.Add(name); }
    public static void Stop(string name) { Send("stop\t" + name); lock (state) { started.Remove(name); state.Remove(name); } }
    public static void StopAll() { Send("stopall"); lock (state) { started.Clear(); state.Clear(); } }
    public static void SetEq(string name, double[] freqs, double[] gains, double q, double pre, double shelfFc, double shelfDb) {
        var fs = new List<string>(); foreach (var x in freqs) fs.Add(N(x));
        var gs = new List<string>(); foreach (var x in gains) gs.Add(N(x));
        Send("eq\t" + name + "\t" + string.Join(",", fs.ToArray()) + "\t" + string.Join(",", gs.ToArray()) + "\t" + N(q) + "\t" + N(pre) + "\t" + N(shelfFc) + "\t" + N(shelfDb));
    }
    public static void SetLevel(string name, double vol, bool mute) { Send("level\t" + name + "\t" + N(vol) + "\t" + (mute ? "1" : "0")); }
    public static bool IsOn(string name) { lock (state) return started.Contains(name); }
    static string[] Get(string name) { lock (state) { string[] f; return state.TryGetValue(name, out f) ? f : null; } }
    public static float Peak(string name) { var f = Get(name); float p; return f != null && float.TryParse(f[1], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out p) ? p : 0f; }
    public static string Status(string name) { if (!IsOn(name)) return "off"; var f = Get(name); return f != null ? f[2] : "starting"; }
    public static bool IsExclusive(string name) { var f = Get(name); return f != null && f[3] == "1"; }
}

// ---- the sound engine itself (its own small program, started as one of Discord's): plays the paths it's told to
public static class UmEngineHost {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFileW(string name, int access, int share, IntPtr sa, int disp, int flags, IntPtr tmpl);
    static double[] Nums(string s) { var r = new List<double>(); foreach (var x in s.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries)) r.Add(double.Parse(x, System.Globalization.CultureInfo.InvariantCulture)); return r.ToArray(); }
    static double D(string s) { return double.Parse(s, System.Globalization.CultureInfo.InvariantCulture); }
    public static void Main(string[] args) {
        if (args.Length < 2) return;
        string name = args[0]; int owner = int.Parse(args[1]);
        IntPtr hc = new IntPtr(-1), hs = new IntPtr(-1);
        for (int i = 0; i < 50 && (hc == new IntPtr(-1) || hs == new IntPtr(-1)); i++) {
            if (hc == new IntPtr(-1)) hc = CreateFileW(@"\\.\pipe\" + name + "-cmd", unchecked((int)0x80000000) /* read */, 0, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (hs == new IntPtr(-1)) hs = CreateFileW(@"\\.\pipe\" + name + "-st", 0x40000000 /* write */, 0, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (hc == new IntPtr(-1) || hs == new IntPtr(-1)) Thread.Sleep(100);
        }
        if (hc == new IntPtr(-1) || hs == new IntPtr(-1)) return;
        var rd = new System.IO.StreamReader(new System.IO.FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(hc, true), System.IO.FileAccess.Read, 4096, false), System.Text.Encoding.UTF8);
        var wr = new System.IO.StreamWriter(new System.IO.FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(hs, true), System.IO.FileAccess.Write, 4096, false), new System.Text.UTF8Encoding(false));
        wr.AutoFlush = true;
        // state back to Unmusique ~20 times a second; leave as soon as Unmusique is gone
        var tick = new Thread(() => {
            try {
                while (true) {
                    Thread.Sleep(50);
                    try { if (Process.GetProcessById(owner).HasExited) break; } catch { break; }
                    var sb = new System.Text.StringBuilder("state\t");
                    foreach (var n in UmRoute.Names())
                        sb.Append(n + "|" + UmRoute.Peak(n).ToString("0.###", System.Globalization.CultureInfo.InvariantCulture) + "|" + UmRoute.Status(n).Replace("|", "/").Replace(";", ",") + "|" + (UmRoute.IsExclusive(n) ? "1" : "0") + ";");
                    wr.WriteLine(sb.ToString());
                }
            } catch { }
            try { UmRoute.StopAll(); } catch { }
            Environment.Exit(0);
        }) { IsBackground = true };
        tick.Start();
        try {
            string ln;
            while ((ln = rd.ReadLine()) != null) {
                var f = ln.Split('\t');
                try {
                    switch (f[0]) {
                        case "start": UmRoute.Start(f[1], f[2], f[3], f[4] == "1"); break;
                        case "stop": UmRoute.Stop(f[1]); break;
                        case "stopall": UmRoute.StopAll(); break;
                        case "eq": UmRoute.SetEq(f[1], Nums(f[2]), Nums(f[3]), D(f[4]), D(f[5]), D(f[6]), D(f[7])); break;
                        case "level": UmRoute.SetLevel(f[1], D(f[2]), f[3] == "1"); break;
                        case "quit": UmRoute.StopAll(); Environment.Exit(0); break;
                    }
                } catch { }
            }
        } catch { }
        try { UmRoute.StopAll(); } catch { }
        Environment.Exit(0);
    }
}

// ---- the channel paths, wherever they run: in the sound engine (inside Discord's family) when it's connected,
// otherwise right here in Unmusique
public static class UmR {
    public static volatile bool UseEngine;
    static bool E { get { return UseEngine && UmEngineLink.Alive; } }
    public static void Start(string name, string src, string dst, bool loop) { if (E) UmEngineLink.Start(name, src, dst, loop); else UmRoute.Start(name, src, dst, loop); }
    public static void Stop(string name) { if (E) UmEngineLink.Stop(name); else UmRoute.Stop(name); }
    public static void StopAll() { if (E) UmEngineLink.StopAll(); UmRoute.StopAll(); }
    public static bool IsOn(string name) { return E ? UmEngineLink.IsOn(name) : UmRoute.IsOn(name); }
    public static void SetEq(string name, double[] freqs, double[] gains, double q, double pre, double shelfFc, double shelfDb) { if (E) UmEngineLink.SetEq(name, freqs, gains, q, pre, shelfFc, shelfDb); else UmRoute.SetEq(name, freqs, gains, q, pre, shelfFc, shelfDb); }
    public static void SetLevel(string name, double vol, bool mute) { if (E) UmEngineLink.SetLevel(name, vol, mute); else UmRoute.SetLevel(name, vol, mute); }
    public static float Peak(string name) { return E ? UmEngineLink.Peak(name) : UmRoute.Peak(name); }
    public static string Status(string name) { return E ? UmEngineLink.Status(name) : UmRoute.Status(name); }
    public static bool IsExclusive(string name) { return E ? UmEngineLink.IsExclusive(name) : UmRoute.IsExclusive(name); }
}
'@
function Load-Router {
    if ($RouteOk) { return $true }
    if ($RouteFail) { return $false }
    try { Add-Type -TypeDefinition $routeCs -Language CSharp -ErrorAction Stop; $script:RouteOk = $true; Start-SessionPoll }
    catch { $script:RouteFail = $_.Exception.Message; Write-Log 'eq' ('channel audio engine failed to load: ' + $RouteFail) }
    return $RouteOk
}
$SessSync = [hashtable]::Synchronized(@{ List = @(); Active = @(); At = [DateTime]::MinValue; Stop = $false; Kick = $false; Live = 0; N = 0; Auto = $false })
function Start-SessionPoll {
    try {
        $sp = [powershell]::Create()
        [void]$sp.AddScript({ param($sy)
            while (-not $sy.Stop) {
                try { $sy.List = @([UmRoute]::Sessions()); $sy.Active = @([UmRoute]::SessionsActive()); $sy.At = [DateTime]::Now } catch {}
                # are you live on Discord? (checked every other round, only when streaming mode may switch by itself)
                $sy.N = [int]$sy.N + 1
                if ($sy.Auto -and ($sy.N % 2) -eq 0) { try { $sy.Live = [UmRoute]::DiscordLive() } catch { $sy.Live = -1 } }
                for ($i = 0; $i -lt 15 -and -not $sy.Kick -and -not $sy.Stop; $i++) { Start-Sleep -Milliseconds 100 }
                $sy.Kick = $false
            }
        }).AddArgument($SessSync)
        [void]$sp.BeginInvoke()
    } catch {}
}
function Read-Sessions([switch]$OnlyPlaying) {
    if (([DateTime]::Now - $SessSync.At).TotalSeconds -lt 5) { return $(if ($OnlyPlaying) { @($SessSync.Active) } else { @($SessSync.List) }) }
    if ($OnlyPlaying) { return @([UmRoute]::SessionsActive()) } else { return @([UmRoute]::Sessions()) }
}
function Is-CableName([string]$n) { return (($n -match 'Voicemeeter|VB-Audio|Hi-?Fi Cable|^CABLE[- ]|\bCABLE (Input|Output)\b|Virtual Audio Cable|\bVAC\b|^Unmusique ')) }
# playback devices: @{ Id; Name; Cable }
$DevCache = @{ OutAt = [DateTime]::MinValue; Out = @(); InAt = [DateTime]::MinValue; In = @() }
function Get-Outputs([switch]$Fresh) {
    if (-not $Fresh -and ([DateTime]::Now - $DevCache.OutAt).TotalMilliseconds -lt 2500) { return $DevCache.Out }
    $list = @(Get-OutputsNow); $DevCache.Out = $list; $DevCache.OutAt = [DateTime]::Now
    return $list
}
function Get-OutputsNow {
    $list = @(); if (-not (Load-Router)) { return $list }
    foreach ($ln in @([UmRoute]::Outputs())) { $pp = ([string]$ln).Split('|', 2); if ($pp.Count -eq 2) { $if0 = [string][UmRoute]::IfaceOfId($pp[0]); $list += @{ Id = $pp[0]; Name = $pp[1]; Iface = $if0; Cable = (Is-CableName ($pp[1] + ' ' + $if0)) } } }
    return $list
}
function Get-Inputs([switch]$Fresh) {
    if (-not $Fresh -and ([DateTime]::Now - $DevCache.InAt).TotalMilliseconds -lt 2500) { return $DevCache.In }
    $list = @(Get-InputsNow); $DevCache.In = $list; $DevCache.InAt = [DateTime]::Now
    return $list
}
function Get-InputsNow {
    $list = @(); if (-not (Load-Router)) { return $list }
    foreach ($ln in @([UmRoute]::Inputs())) { $pp = ([string]$ln).Split('|', 2); if ($pp.Count -eq 2) { $if0 = [string][UmRoute]::IfaceOfId($pp[0]); $list += @{ Id = $pp[0]; Name = $pp[1]; Iface = $if0; Cable = (Is-CableName ($pp[1] + ' ' + $if0)) } } }
    return $list
}
function Get-Cables { return @(Get-Outputs | Where-Object { $_.Cable }) }
# More cables: any spare playback device you don't listen to (a monitor's HDMI sound, a second sound card...) can carry
# a channel too. Unmusique mutes that device, so it stays silent, and picks up what plays into it like a cable.
function Get-ChanDevices([switch]$All) {
    $outs = @(Get-Outputs); $ph = Get-Physical
    $busy = @{}; foreach ($cn in $ChanApp) { $oo = [string]$S[('Out' + $cn)]; if ($oo) { $busy[$oo] = $true } }
    $list = @()
    foreach ($o2 in $outs) {
        if ($o2.Cable) { $list += @{ Id = $o2.Id; Name = $o2.Name; Spare = $false } }
        elseif (($S.SpareOuts -or $All) -and $o2.Id -ne $ph -and -not $busy[$o2.Id]) { $list += @{ Id = $o2.Id; Name = $o2.Name; Spare = $true } }
    }
    return $list
}
# mute spare outputs while they carry a channel; put them back as they were when they stop (or Unmusique closes)
function Update-SpareMutes([switch]$ReleaseAll) {
    if (-not $S.MutedSpares) { $S.MutedSpares = @{} }
    if (-not $ReleaseAll -and -not (Load-Router)) { return }
    if ($ReleaseAll -and -not $S.MutedSpares.Count) { return }
    if ($ReleaseAll -and -not (Load-Router)) { return }
    $cables = @{}; foreach ($o2 in @(Get-Outputs)) { if ($o2.Cable) { $cables[$o2.Id] = $true } }
    $inUse = @{}
    if (-not $ReleaseAll -and $S.Channels) { foreach ($cn in $ChanApp) { $id = [string]$S[('Route' + $cn)]; if ($id -and -not $cables[$id]) { $inUse[$id] = $true } } }
    foreach ($id in @($inUse.Keys)) {
        if (-not $S.MutedSpares.ContainsKey($id)) { $S.MutedSpares[$id] = [int][UmRoute]::OutputMuted($id); Queue-Save }
        if ([UmRoute]::OutputMuted($id) -ne 1) { [void][UmRoute]::SetOutputMute($id, $true) }
    }
    foreach ($id in @($S.MutedSpares.Keys)) {
        if ($inUse[$id]) { continue }
        if ([int]$S.MutedSpares[$id] -ne 1) { [void][UmRoute]::SetOutputMute($id, $false) }
        $S.MutedSpares.Remove($id); Queue-Save
    }
}
function Short-Name([string]$n) { return ($n -replace '\s*\((VB-Audio|Voicemeeter)[^)]*\)', '').Trim() }
# your real speakers / headphones: the one you picked, else Windows' default if it isn't a cable, else the first real one
$PhysCache = @{ Id = ''; At = [DateTime]::MinValue }
function Get-Physical([switch]$Fresh) {
    if (-not $Fresh -and $PhysCache.Id -and ([DateTime]::Now - $PhysCache.At).TotalSeconds -lt 3) { return $PhysCache.Id }
    $outs = @(Get-Outputs); $id = ''
    if ($S.OutId) { foreach ($o2 in $outs) { if ($o2.Id -eq $S.OutId -and -not $o2.Cable) { $id = $o2.Id } } }
    if (-not $id) { $def = ''; try { $def = [UmRoute]::DefaultOutputId() } catch {}; foreach ($o2 in $outs) { if ($o2.Id -eq $def -and -not $o2.Cable) { $id = $def } } }
    if (-not $id) { foreach ($o2 in $outs) { if (-not $o2.Cable) { $id = $o2.Id; break } } }
    $PhysCache.Id = $id; $PhysCache.At = [DateTime]::Now
    return $id
}
function Get-MicIn {
    $ins = @(Get-Inputs)
    if ($S.MicIn) { foreach ($i2 in $ins) { if ($i2.Id -eq $S.MicIn) { return $i2.Id } } }
    $def = ''; try { $def = [UmRoute]::DefaultInputId() } catch {}
    foreach ($i2 in $ins) { if ($i2.Id -eq $def -and -not (Cable-Kind ($i2.Name + ' ' + $i2.Iface))) { return $def } }
    foreach ($i2 in $ins) { if (-not (Cable-Kind ($i2.Name + ' ' + $i2.Iface))) { return $i2.Id } }
    return ''
}
# a channel's EQ, volume and mute into its running path (cheap, called on every EQ change)
function Push-ChanEq([string]$cn) {
    if (-not $RouteOk -or -not [UmR]::IsOn($cn)) { return }
    $pr = $S.Profiles[$cn]; $gd = New-Object double[] 10; $pre = 0.0; $sh = 0.0
    if ($pr.On) { for ($i = 0; $i -lt 10; $i++) { $gd[$i] = [double]$pr.Gains[$i] }; $pre = [double]$pr.Preamp; if ($pr.Bass) { $sh = [double]$BassGain } }
    [UmR]::SetEq($cn, $Freqs, $gd, [double]$BandQ, $pre, [double]$BassFc, $sh)
    [UmR]::SetLevel($cn, [double]$pr.Vol * (Game-Comp $cn), [bool]$pr.Mute)
}
function Push-AllEq { foreach ($cn in $ChanRouted) { try { Push-ChanEq $cn } catch {} } }
# starts / stops each channel's path to match the settings
$DirectWarned = @{}; $DirectSince = @{}; $DirectSeen = @{}
function Update-Routes {
    if (-not $S.Channels) {
        if ($RouteOk) { try { [UmR]::StopAll() } catch {} }
        foreach ($k in @($RouteIds.Keys)) { $RouteIds[$k] = '' }
        Restore-Default; try { Update-SpareMutes -ReleaseAll } catch {}; try { [UmRoute]::KeepAlive(@()) } catch {}; return
    }
    if (-not (Load-Router)) { return }
    $phys = Get-Physical
    $outsNow = @(Get-Outputs)
    foreach ($cn in $ChanRouted) {
        $cab = [string]$S[('Route' + $cn)]
        if ($cab) { $nm0 = $null; foreach ($o3 in $outsNow) { if ($o3.Id -eq $cab) { $nm0 = $o3 } }; if ($nm0 -and -not (Cable-Fits $cn $nm0)) { $S[('Route' + $cn)] = ''; $cab = ''; Queue-Save } }
        if ($cn -eq 'Mic') { $src = $(if ($cab) { Get-MicIn } else { '' }); $dst = $cab; $loop = $false }
        else {
            $src = $cab; $dst = $phys; $loop = $true
            $own = [string]$S[('Out' + $cn)]
            if ($own) { foreach ($o3 in $outsNow) { if ($o3.Id -eq $own -and -not $o3.Cable) { $dst = $own } } }
        }
        if ((Is-Direct $cn) -and $cab) {
            $selfPick = @(Read-Sessions -OnlyPlaying | Where-Object { ([string]$_).EndsWith('|' + $cab) } | ForEach-Object { ([string]$_).Split('|')[0] })
            # apps that record what you hear (Discord while you stream, Medal, OBS) show up on every output they listen
            # to; that isn't them playing there (Discord counts on Chat only, where it can really be set to play)
            $selfPick = @($selfPick | Where-Object { -not (Is-Recorder $_) -or ($cn -eq 'Chat' -and $_ -match '^discord') })
            if ($selfPick.Count) { $DirectSeen[$cn] = [DateTime]::Now; if (-not $DirectSince[$cn]) { $DirectSince[$cn] = [DateTime]::Now } }
            # keep the route steady for 15 s after the app was last heard on the cable. A game's audio dips to silence
            # between sounds; without this hold the route stopped and started on every dip, which was the stutter.
            if (-not $DirectSeen[$cn] -or ([DateTime]::Now - $DirectSeen[$cn]).TotalSeconds -gt 15) { $cab = ''; $DirectSince.Remove($cn); $DirectSeen.Remove($cn); $DirectWarned.Remove($cn) }
            elseif (-not $DirectWarned[$cn] -and $selfPick.Count -and $DirectSince[$cn] -and ([DateTime]::Now - $DirectSince[$cn]).TotalSeconds -gt 12) {
                $DirectWarned[$cn] = $true
                $an0 = Get-AppName $selfPick[0]
                Set-Note ($an0 + ' is set to ' + (Cable-NameFor $cn) + ' in its own settings. Set its output to Default there: then it plays straight to your speakers with no delay, and your stream won''t double it.')
                Write-Log 'channels' ($selfPick[0] + ' picked the ' + $cn + ' cable itself; kept that path running')
            }
        }
        if (-not $cab -or -not $src -or -not $dst) { if ($RouteIds[$cn]) { [UmR]::Stop($cn); $RouteIds[$cn] = '' }; continue }
        $key = $src + '>' + $dst
        if ($RouteIds[$cn] -ne $key -or -not [UmR]::IsOn($cn)) { [UmR]::Start($cn, $src, $dst, $loop); $RouteIds[$cn] = $key }
        Push-ChanEq $cn
    }
    try { Update-SpareMutes } catch {}
    try {
        $warm = @(); foreach ($cn in $ChanApp) { $cb2 = [string]$S[('Route' + $cn)]; if ($cb2) { $warm += $cb2 } }
        [UmRoute]::KeepAlive([string[]]@($warm | Select-Object -Unique))
    } catch {}
    Ensure-RealDefault
}
# Windows' default output must be your real speakers / headphones, never one of the channel cables: if it's a cable,
# every app that plays to "default" lands on that channel and can't be moved off it (Voicemeeter's setup can do this)
# Keep it simple: Windows' default output has to be your real speakers / headphones, or nothing reaches Equalizer APO
# there (Voicemeeter's own mixer skips it). A default left on one of Unmusique's cables goes back to your speakers.
function Fix-SimpleDefault {
    if ($S.Channels) { return }
    $ids = @{}; foreach ($cn in $ChanRouted) { $rid = [string]$S[('Route' + $cn)]; if ($rid) { $ids[$rid] = $true } }
    if (-not $ids.Count -and -not $S.OutId) { return }   # never used channels: nothing of ours to undo
    if (-not (Load-Router)) { return }
    foreach ($role in 0, 1, 2) {
        $d0 = ''; try { $d0 = [UmRoute]::DefaultOutputIdRole($role) } catch {}
        if (-not $d0) { continue }
        $ours = $ids[$d0] -or ((Short-Name ([string][UmRoute]::NameOfId($d0))) -match '^Unmusique ')
        if (-not $ours) { continue }
        $ph = Get-Physical -Fresh
        if ($ph -and $ph -ne $d0 -and [UmRoute]::SetDefaultOutputRole($ph, $role)) { Write-Log 'eq' ('default output was ' + [UmRoute]::NameOfId($d0) + ', back to ' + [UmRoute]::NameOfId($ph) + ' so the EQ reaches it') }
    }
}
function Release-Ours {
    $ids = @{}; foreach ($cn in $ChanRouted) { $rid = [string]$S[('Route' + $cn)]; if ($rid) { $ids[$rid] = $true } }
    foreach ($c in @(Get-Cables)) { if ((Short-Name $c.Name) -match '^Unmusique ') { $ids[$c.Id] = $true } }
    if (-not $ids.Count) { return }
    foreach ($ln in @(Read-Sessions -OnlyPlaying)) {
        $pp = ([string]$ln).Split('|', 2); if ($pp.Count -ne 2) { continue }
        if ($ids[$pp[1]] -and $pp[0] -ne 'Unmusique') { try { [void][UmRoute]::SetAppOutput($pp[0], ''); Write-Log 'eq' ($pp[0] + ' was still on an Unmusique cable; back to your speakers') } catch {} }
    }
}
function Browser-Default { return ($S.Channels -and -not $S.StreamMode -and [string]$S.RouteBrowser -and -not ($S.ChanOff -and $S.ChanOff['Browser'])) }
function Ensure-RealDefault {
    if (-not $RouteOk) { return }
    $def = ''; try { $def = [UmRoute]::DefaultOutputId() } catch {}
    if (Browser-Default) {
        # remember your real speakers first, so everything still ends up there
        if (-not $S.OutId) { $ph1 = Get-Physical -Fresh; if ($ph1) { $S.OutId = $ph1; Queue-Save } }
        $rb = [string]$S.RouteBrowser
        if ($def -ne $rb) { if ([UmRoute]::SetDefaultOutputRole($rb, 0) -and [UmRoute]::SetDefaultOutputRole($rb, 1)) { $script:BrowserDefSet = $true; $PhysCache.At = [DateTime]::MinValue } }
        else { $script:BrowserDefSet = $true }
        # voice chat's default stays on your real speakers, so Discord & co. never fall into Browser
        $ph3 = [string]$S.OutId; $dc = ''; try { $dc = [UmRoute]::DefaultOutputIdRole(2) } catch {}
        if ($ph3 -and $dc -ne $ph3) { [void][UmRoute]::SetDefaultOutputRole($ph3, 2) }
        return
    }
    if (-not $def) { return }
    $isCab = $false; foreach ($c in @(Get-Outputs)) { if ($c.Id -eq $def -and $c.Cable) { $isCab = $true } }
    if (-not $isCab) { return }
    $ph = Get-Physical -Fresh
    if ($ph -and $ph -ne $def -and [UmRoute]::SetDefaultOutput($ph)) {
        Write-Log 'channels' ('Windows'' default output was a cable (' + [UmRoute]::NameOfId($def) + '); put it back to ' + [UmRoute]::NameOfId($ph))
        $PhysCache.At = [DateTime]::MinValue
    }
    $script:BrowserDefSet = $false
}
$BrowserDefSet = $false
# where "Speakers" is for an app: with Browser holding the default, your real speakers by name; otherwise just the default
# (while streaming too: an app is moved by naming the device, since clearing its pick doesn't move it while it plays)
function Speaker-Target { if ((Browser-Default) -or ($S.Channels -and $S.StreamMode)) { return [string](Get-Physical) } return '' }
# "Other apps go to Aux": the Aux cable becomes Windows' default output while Unmusique runs (put back when it closes)
$AuxSet = $false
$SpareQuiet = @{}
function Restore-Default {
    if ($RouteOk -and $BrowserDefSet) { $ph2 = Get-Physical -Fresh; if ($ph2) { try { [void][UmRoute]::SetDefaultOutput($ph2) } catch {} }; $script:BrowserDefSet = $false }
    if (-not $RouteOk) { return }
    $aux = [string]$S.RouteAux; $def = ''; try { $def = [UmRoute]::DefaultOutputId() } catch {}
    if ($aux -and $def -eq $aux) { $ph = Get-Physical -Fresh; if ($ph) { [void][UmRoute]::SetDefaultOutput($ph) } }
    $script:AuxSet = $false
}
# is something actually coming through a channel?
function Get-RouteState([string]$cn) {
    if ($cn -eq 'Master') { return 'live' }
    if (-not $S.Channels) { return 'off' }
    $cab = [string]$S[('Route' + $cn)]
    if (-not $cab) { return 'none' }
    if (-not $RouteOk) { return 'engine' }
    $st = [string][UmR]::Status($cn)
    if ($st -like 'error*' -or $st -in 'cable missing', 'output missing', 'cable is the default output', 'unsupported cable format', 'no speakers') { return $st }
    if ($cn -eq 'Mic') { return $(if ($st -eq 'running') { 'live' } else { 'waiting' }) }
    $apps = @(); try { $apps = @([UmRoute]::AppsOn($cab) | Where-Object { $_ -notin 'powershell', 'unmusique', 'audiodg' }) } catch {}
    if ($apps.Count -and $S.MutedSpares.ContainsKey($cab) -and $SpareQuiet[$cn] -and ([DateTime]::Now - $SpareQuiet[$cn]).TotalSeconds -gt 5) { return 'spare silent' }
    return $(if ($apps.Count) { 'live' } else { 'waiting' })
}
# app volume that still works once an app plays into a cable
# the main volume slider: it changes only the current music app's own volume, on whatever device it plays to (its
# channel cable included). It never changes the whole-PC volume, even when the app has no sound open right now.
function Set-AppVol([float]$lv) {
    if (-not $AudioOk -or -not $M.Proc) { return }
    if ($RouteOk -and [UmRoute]::SetAppVolume($M.Proc, $lv)) { return }   # every session the app has, on every device
    [void][UmAudio]::SetVolume($M.Proc, $lv)                              # fallback: its session on the default device
}
# a channel's volume / mute changed (Master lives in Equalizer APO, the rest in their paths)
function Set-ChanLevel([string]$cn, [double]$vol, $mute) {
    $pr = $S.Profiles[$cn]
    if ($null -ne $vol -and $vol -ge 0) { $pr.Vol = [Math]::Max(0.0, [Math]::Min(1.0, $vol)) }
    if ($null -ne $mute) { $pr.Mute = [bool]$mute }
    if (Is-Direct $cn) { try { Apply-DirectVolumes -Force } catch {} }
    if ($cn -eq 'Master') { $chanApply.Stop(); $chanApply.Start() } else { try { if ($RouteOk -and [UmR]::IsOn($cn)) { [UmR]::SetLevel($cn, [double]$pr.Vol * (Game-Comp $cn), [bool]$pr.Mute) } } catch {} }
    Queue-Save
}
$chanApply = New-Object Windows.Threading.DispatcherTimer
$chanApply.Interval = [TimeSpan]::FromMilliseconds(90)
$chanApply.Add_Tick({ $chanApply.Stop(); try { Apply-Eq } catch {} })

# ---- which app goes where
$ChanApps = @{
    Browser = @('chrome', 'msedge', 'firefox', 'opera', 'brave', 'vivaldi', 'arc', 'librewolf', 'waterfox', 'zen', 'thorium', 'yandex', 'floorp', 'chromium')
    Media = @('spotify', 'itunes', 'applemusic', 'amazon music', 'deezer', 'tidal', 'vlc', 'foobar2000', 'musicbee', 'aimp', 'winamp', 'cider', 'microsoft.media.player', 'qobuz', 'plexamp', 'soundcloud', 'youtube music')
    Chat  = @('discord', 'discordptb', 'discordcanary', 'teamspeak3', 'ts3client_win64', 'teamspeak', 'zoom', 'slack', 'teams', 'ms-teams', 'skype', 'mumble', 'element', 'guilded', 'whatsapp', 'telegram', 'signal', 'vesktop', 'webcord')
}
$GuessCache = @{}
function Guess-Channel([string]$proc) {
    $gk = $proc.ToLowerInvariant()
    if ($GuessCache.ContainsKey($gk)) { return $GuessCache[$gk] }
    $gv = Guess-ChannelNow $proc; $GuessCache[$gk] = $gv; return $gv
}
function Guess-ChannelNow([string]$proc) {
    $pl = $proc.ToLowerInvariant()
    foreach ($cn in 'Chat', 'Media', 'Browser') { if ($ChanApps[$cn] -contains $pl) { return $cn } }
    # recorders and overlays (Medal, OBS...) aren't games: they stay on your speakers and never take Game's place
    if ($pl -match '^(medal|medalencoder|obs64|obs32|obs|streamlabs obs|nvcontainer|nvidia share|nvsphelper64|outplayed|overwolf|xboxgamebarwidgets|gamebar|gamebarftserver|insights capture|plays|action|bandicam|fraps)$') { return '*speakers' }
    if ($pl -match '^osu!?$|^osu!\.exe$|^osulazer$') { return 'Game' }
    try {
        $path = [string](Get-Process -Name $proc -ErrorAction SilentlyContinue | Where-Object { $_.Path } | Select-Object -First 1).Path
        if ($path -match '(?i)\\osu!\\|\\osulazer\\|steamapps\\common|Epic Games|Riot Games|\\Games\\|EA Games|Ubisoft Game Launcher\\games|Battle\.net|Rockstar Games|GOG Galaxy\\Games|XboxGames|Minecraft|Roblox') { return 'Game' }
    } catch {}
    if ($pl -match 'robloxplayer|javaw|minecraft|valorant|cs2|fortnite|overwatch|r5apex|league of legends|dota2|gta5|eldenring|cod') { return 'Game' }
    return ''
}
# a moment after moving an app: did it really go? Some apps (Discord, games with their own audio setting) pick their
# own output device, and then only their own setting can move them
$AppCheck = $null
$appCheckTimer = New-Object Windows.Threading.DispatcherTimer
$appCheckTimer.Interval = [TimeSpan]::FromMilliseconds(1800)
$appCheckTimer.Add_Tick({ $appCheckTimer.Stop(); try {
    if (-not $AppCheck) { return }
    $it = @(Get-ChanSessions | Where-Object { $_.Proc -eq $AppCheck.Proc } | Select-Object -First 1)
    if ($it.Count -and [string]$it[0].Chan -ne [string]$AppCheck.Want) {
        $an = Get-AppName $AppCheck.Proc
        Set-Note $(if ($AppCheck.Proc -match '^(chrome|msedge|firefox|opera|brave|vivaldi|arc)$') { $an + ' moves once its sound restarts: close and reopen ' + $an + ' (or stop everything playing in it for a few seconds).' } else { $an + ' picks its own output device, so it stayed put. In ' + $an + '''s audio settings, pick the "' + $(if ($AppCheck.Want) { Cable-NameFor $AppCheck.Want } else { 'Default' }) + '" output instead.' })
        $AppPending.Remove($AppCheck.Proc.ToLowerInvariant())
        Write-Log 'channels' ($AppCheck.Proc + ' didn''t move to ' + $(if ($AppCheck.Want) { $AppCheck.Want } else { 'speakers' }))
    }
    $script:AppCheck = $null
    if ($S.View -eq 'AppEq') { Fill-AppsBox }
} catch {} })
function Release-StrayApps {
    if (-not (Load-Router)) { return }
    $live = @{}; if ($S.Channels) { foreach ($cn in $ChanRouted) { $rid = [string]$S[('Route' + $cn)]; if ($rid) { $live[$rid] = $true } } }
    $cab = @{}; foreach ($c in @(Get-Cables)) { $cab[$c.Id] = $true }
    foreach ($ln in @(Read-Sessions -OnlyPlaying)) {
        $pp = ([string]$ln).Split('|', 2); if ($pp.Count -ne 2) { continue }
        if ($cab[$pp[1]] -and -not $live[$pp[1]] -and $pp[0] -ne 'Unmusique') {
            try { [void][UmRoute]::SetAppOutput($pp[0], (Speaker-Target)); $S.AppMap.Remove($pp[0].ToLowerInvariant()); $script:AutoSorted.Remove($pp[0].ToLowerInvariant()); Queue-Save } catch {}
        }
    }
}
# Game and Chat can play straight to your speakers ("direct"): no extra delay at all, and nothing of theirs goes
# through Unmusique's own output, so a Discord screen share doesn't pick up a second copy. Their volume slider sets
# the apps' own volume instead (their EQ is off while direct).
$GameLive = $false; $GameSeenAt = [DateTime]::MinValue
# Game's boost rides on everything coming out of your speakers while a game plays, so the other channels (Discord,
# Spotify, Browser) are turned down by the same amount at that moment: they stay as loud as you set them
function Game-Comp([string]$cn) {
    if ($cn -eq 'Game' -or $cn -eq 'Master' -or -not $GameLive) { return 1.0 }
    $gp0 = $S.Profiles['Game']; if (-not $gp0 -or -not $gp0.On) { return 1.0 }
    $db = [double]$gp0.Preamp
    # the voice / music range of the EQ (250 Hz to 4 kHz) is what you hear as "louder"
    $sum = 0.0; for ($i = 3; $i -le 7; $i++) { $sum += [double]$gp0.Gains[$i] }; $db += $sum / 5.0
    if ($gp0.Bass) { $db += 1.0 }
    if ($db -le 0.05) { return 1.0 }
    return [Math]::Pow(10, -$db / 20.0)
}
$gameCompSoon = New-Object Windows.Threading.DispatcherTimer
$gameCompSoon.Interval = [TimeSpan]::FromMilliseconds(160)
$gameCompSoon.Add_Tick({ $gameCompSoon.Stop(); Apply-GameComp })
function Apply-GameComp {
    try { Apply-DirectVolumes -Force } catch {}
    foreach ($cn in $ChanRouted) { if ($cn -ne 'Game' -and $cn -ne 'Mic') { try { if ($RouteOk -and [UmR]::IsOn($cn)) { $pr = $S.Profiles[$cn]; [UmR]::SetLevel($cn, [double]$pr.Vol * (Game-Comp $cn), [bool]$pr.Mute) } } catch {} } }
}
# is a game making sound right now (on the Game channel)?
function Update-GameLive {
    $live = $false
    if ($S.Channels -and (Is-Direct 'Game') -and $RouteOk -and -not ($S.ChanOff -and $S.ChanOff['Game'])) {
        # a game counts as "on" for as long as it's open with sound (menus and gaps between songs included), and
        # for 15 s after it goes away, so the boost and the turn-down of the others don't keep switching back and forth
        foreach ($it in @(Get-ChanSessions)) { if ([string]$it.Chan -eq 'Game') { $live = $true; break } }
        if ($live) { $script:GameSeenAt = [DateTime]::Now }
        elseif ($GameLive -and ([DateTime]::Now - $GameSeenAt).TotalSeconds -lt 15) { $live = $true }
    }
    if ($live -ne $GameLive) {
        $script:GameLive = $live
        Write-Log 'eq' $(if ($live) { 'a game is playing: Game''s EQ is on' } else { 'no game playing: Game''s EQ is off' })
        try { Apply-Eq } catch {}
        Apply-GameComp
        try { Set-LogoCalm ([bool]($GameLive -and $MiniOn)) } catch {}
    }
}
# Streaming mode: every channel plays straight to your speakers, because a Discord screen share records each app AND
# Unmusique's own copy of it (that's the doubled audio). Master's EQ still applies; channel EQs rest until it's off.
function Is-Direct([string]$cn) {
    if ($S.StreamMode -and -not $EngOn -and $cn -in 'Game', 'Chat', 'Media', 'Browser') { return $true }
    return ($cn -in 'Game', 'Chat' -and $S.Direct -and [bool]$S.Direct[$cn])
}
function Set-StreamMode([bool]$on) {
    $S.StreamMode = $on; Queue-Save
    $DirVolSet.Clear()
    # the order keeps sound playing the whole time: going live, apps move to your speakers first and then their
    # channel paths stop; afterwards the paths start first and then the apps move back onto them
    if ($on) { Move-ChanApps; try { Update-Routes } catch {} }
    else { try { Update-Routes } catch {}; Move-ChanApps }
    if ($on) { try { Apply-DirectVolumes -Force } catch {} }
    else { foreach ($it in @(Get-ChanSessions)) { if (-not (Is-Direct ([string]$it.Chan))) { try { [void][UmRoute]::SetAppVolume($it.Proc, [float]1.0) } catch {} } } }
    # check again shortly: an app that didn't move gets another go, and its path is kept running (doubled on the
    # stream is better than silent)
    $script:StreamStep = 0; $script:DiagStart = [DateTime]::Now; $script:DiagAt = [DateTime]::MinValue
    $streamRecheck.Stop(); $streamRecheck.Start()
    Set-Note $(if ($on) { 'Streaming mode on: everything plays straight to your speakers, so your stream has no doubled audio' } else { 'Streaming mode off: channels are back to their own EQs' })
    try { Refresh-PerApp } catch {}
}
# every app with sound goes to where its channel lives right now (your speakers while streaming, its cable after)
function Move-ChanApps([switch]$Quiet) {
    foreach ($it in @(Get-ChanSessions)) {
        $k = $it.Proc.ToLowerInvariant()
        if (Is-Recorder $it.Proc) { continue }
        $w = $(if ($S.UserPicked -and $S.UserPicked.ContainsKey($k)) { [string]$S.UserPicked[$k] } else { Guess-Channel $it.Proc })
        if ($w -eq '*speakers') { $w = '' }
        if ($w -and (Chan-On $w)) {
            $ok0 = $false; try { $ok0 = [bool](Assign-App $it.Proc $w) } catch {}
            if (-not $Quiet) { $now0 = ''; try { $now0 = [UmRoute]::NameOfId([string][UmRoute]::AppOutput($it.Proc)) } catch {}; Write-Log 'stream' ($it.Proc + ' -> ' + $w + $(if ($ok0) { ' (set' } else { ' (not set' }) + '; Windows has it on ' + $(if ($now0) { $now0 } else { 'default' }) + ')') }
        }
    }
}
function Is-Recorder([string]$p) { return ($p -match '^(discord|medal|obs|streamlabs|nvcontainer|nvidia share)') }
# going live: an app that still plays into its channel's cable a moment later didn't follow the move (Spotify only
# picks up a new output when it reopens its sound), so its cable is switched off and on once to make it reopen
function Nudge-Stuck {
    if (-not $S.StreamMode -or -not $RouteOk) { return }
    foreach ($cn in $ChanApp) {
        $cab = [string]$S[('Route' + $cn)]; if (-not $cab -or -not (Is-Direct $cn)) { continue }
        $stuck = @(Read-Sessions -OnlyPlaying | Where-Object { ([string]$_).EndsWith('|' + $cab) } | ForEach-Object { ([string]$_).Split('|')[0] } | Where-Object { -not (Is-Recorder $_) -and [string]$S.AppMap[$_.ToLowerInvariant()] -eq $cn })
        if (-not $stuck.Count) { continue }
        $r0 = 'error'; try { $r0 = [string][UmRoute]::Nudge($cab) } catch {}
        Write-Log 'stream' ('still on ' + (Cable-NameFor $cn) + ': ' + ($stuck -join ', ') + '; switched the cable off and on ' + $(if ($r0) { 'failed: ' + $r0 } else { 'to move it' }))
    }
}
$streamRecheck = New-Object Windows.Threading.DispatcherTimer
$streamRecheck.Interval = [TimeSpan]::FromMilliseconds(2500)
$StreamStep = 0
$streamRecheck.Add_Tick({ $streamRecheck.Stop(); try {
    $script:StreamStep++
    $SessSync.Kick = $true
    if ($S.StreamMode -and $StreamStep -eq 1) { Move-ChanApps -Quiet; Nudge-Stuck; $streamRecheck.Start() }   # look once more after the nudge
    else { Move-ChanApps -Quiet }
    Update-Routes; Apply-DirectVolumes -Force
} catch {} })
# the visualizer and Master's meter listen to your real speakers (with channels a cable can be Windows' default
# output, and that cable only carries part of what you hear)
$MeterDev = ''
# how loud your speakers are right now (0..1)
function Out-Peak {
    if ($MeterDev -and $RouteOk) { return [double][UmRoute]::OutputPeak($MeterDev) }
    if ($AudioOk) { return [double][UmAudio]::Peak() }
    return 0.0
}
function Update-MeterDevice {
    $id = ''; if ($S.Channels -and $RouteOk) { try { $id = [string](Get-Physical) } catch {} }
    $script:MeterDev = $id
    if ($AudioOk -and [UmAudio]::MeterId -ne $id) { [UmAudio]::MeterId = $id }
    try { if ([UmViz]::MeterId -ne $id) { [UmViz]::MeterId = $id } } catch {}
}
# streaming mode turns itself on while you're live on Discord, and back off a little after you stop
# (after a restart while it was on by itself, give Discord a moment before deciding the stream is over)
$StreamLiveAt = $(if ($S.StreamByAuto) { [DateTime]::Now.AddSeconds(10) } else { [DateTime]::MinValue })
$StreamHeld = $false   # you switched it off yourself during this stream: leave it off until the stream ends
function Update-StreamAuto {
    $SessSync.Auto = [bool]($S.Channels -and $S.StreamAuto)
    if (-not $SessSync.Auto) {
        # switched off while it was on by itself: put things back
        if ($S.StreamMode -and $S.StreamByAuto) { $S.StreamByAuto = $false; if ($S.Channels) { Set-StreamMode $false } else { $S.StreamMode = $false; Queue-Save } }
        return
    }
    $lv = [int]$SessSync.Live
    if ($EngOn) { $lv = 0 }   # the engine already keeps Unmusique out of your stream
    if ($lv -eq 1) {
        $script:StreamLiveAt = [DateTime]::Now
        if (-not $S.StreamMode -and -not $StreamHeld) {
            $S.StreamByAuto = $true; Set-StreamMode $true; Write-Log 'stream' 'live on Discord: streaming mode on'
            Set-Note 'You went live on Discord: streaming mode is on, so friends hear everything once'
        }
        return
    }
    if (([DateTime]::Now - $StreamLiveAt).TotalSeconds -lt 12) { return }
    $script:StreamHeld = $false
    if ($lv -eq 0 -and $S.StreamMode -and $S.StreamByAuto) {
        $S.StreamByAuto = $false; Set-StreamMode $false; Write-Log 'stream' 'Discord stream ended: streaming mode off'
        Set-Note 'Your Discord stream ended: channels are back to their own EQs'
    }
}
# ---- the sound engine inside Discord's family of programs
# Discord's stream records every program except Discord's own. While Discord runs, the channel paths are played by a
# small Unmusique engine started as one of Discord's programs, so a stream hears each app once (from the app itself),
# never Unmusique's copy. Without Discord, or if that fails, the paths run in Unmusique as before.
$Eng = [hashtable]::Synchronized(@{ Exe = ''; Building = $false; BuildError = '' })
$EngOn = $false; $EngLaunchAt = [DateTime]::MinValue; $EngTriedAt = [DateTime]::MinValue; $EngFails = 0; $EngPid = 0; $EngParent = 0
function Engine-Exe {
    if ($Eng.Exe -and (Test-Path -LiteralPath $Eng.Exe)) { return $Eng.Exe }
    $sha = [Security.Cryptography.SHA256]::Create()
    $h = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($routeCs))) -replace '-', '').Substring(0, 12)
    $dir = Join-Path $DataDir ('engine\' + $h); $exe = Join-Path $dir 'UnmusiqueAudio.exe'
    if (Test-Path -LiteralPath $exe) { $Eng.Exe = $exe; return $exe }
    if ($Eng.Building) { return '' }
    $Eng.Building = $true
    # built once per version, in the background (a second or two)
    $bp = [powershell]::Create()
    [void]$bp.AddScript({ param($src, $dir, $exe, $engSync)
        try {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $prov = New-Object Microsoft.CSharp.CSharpCodeProvider
            $cp = New-Object System.CodeDom.Compiler.CompilerParameters
            $cp.GenerateExecutable = $true; $cp.GenerateInMemory = $false; $cp.OutputAssembly = $exe
            $cp.CompilerOptions = '/target:winexe /optimize+ /main:UmEngineHost'
            [void]$cp.ReferencedAssemblies.Add('System.dll')
            [void]$cp.ReferencedAssemblies.Add('System.Core.dll')
            $res = $prov.CompileAssemblyFromSource($cp, $src)
            if ($res.Errors.HasErrors) { $engSync.BuildError = (@($res.Errors | Where-Object { -not $_.IsWarning } | Select-Object -First 3 | ForEach-Object { $_.ErrorText }) -join ' / ') }
            else { $engSync.Exe = $exe }
            # older engines (other versions) aren't needed any more
            Get-ChildItem -LiteralPath (Split-Path $dir -Parent) -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $dir } | ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop } catch {} }
        } catch { $engSync.BuildError = $_.Exception.Message }
        $engSync.Building = $false
    }).AddArgument($routeCs).AddArgument($dir).AddArgument($exe).AddArgument($Eng)
    [void]$bp.BeginInvoke()
    return ''
}
# move the channel paths to wherever they should run now
function Switch-Paths([bool]$toEngine) {
    try { [UmRoute]::StopAll() } catch {}
    [UmR]::UseEngine = $toEngine
    foreach ($k in @($RouteIds.Keys)) { $RouteIds[$k] = '' }
    try { Update-Routes } catch {}
    try { Push-AllEq } catch {}
}
function Update-Engine {
    if (-not $RouteOk) { return }
    $want = [bool]($S.Channels -and $S.EngineInDiscord)
    $now = [DateTime]::Now
    if ($EngOn) {
        $gone = $false; if ($EngPid) { try { $gone = (Get-Process -Id $EngPid -ErrorAction Stop).HasExited } catch { $gone = $true } }
        if ([UmEngineLink]::Alive -and -not $gone -and $want) { return }
        # Discord closed (the engine goes with it), or it was switched off: back to running the paths here
        Write-Log 'engine' $(if ($want) { 'the engine stopped (Discord closed?); channel paths run in Unmusique again' } else { 'switched off; channel paths run in Unmusique' })
        $script:EngOn = $false; [UmR]::UseEngine = $false
        try { [UmEngineLink]::Close() } catch {}
        Switch-Paths $false
        $script:EngTriedAt = $now
        return
    }
    if (-not $want) { return }
    # waiting for a just-started engine to connect
    if ([UmEngineLink]::Opened -and -not [UmEngineLink]::Alive) {
        if (($now - $EngLaunchAt).TotalSeconds -lt 6) { return }
        Write-Log 'engine' ('the engine didn''t connect' + $(if ([UmEngineLink]::Error) { ': ' + [UmEngineLink]::Error } else { '' }))
        try { [UmEngineLink]::Close() } catch {}; try { if ($EngPid) { Stop-Process -Id $EngPid -Force -ErrorAction SilentlyContinue } } catch {}
        $script:EngFails++; $script:EngTriedAt = $now; return
    }
    if ([UmEngineLink]::Alive) {
        $script:EngOn = $true
        if ($S.StreamMode) { $S.StreamMode = $false; $S.StreamByAuto = $false; Queue-Save }   # the engine replaces streaming mode
        Write-Log 'engine' ('channel paths now run inside Discord (engine ' + $EngPid + ' under Discord ' + $EngParent + '), so streams hear each app once')
        Switch-Paths $true
        Move-ChanApps -Quiet
        $script:DiagStart = [DateTime]::Now; $script:DiagAt = [DateTime]::MinValue
        $script:EngFails = 0
        try { Refresh-PerApp } catch {}
        return
    }
    if (($now - $EngTriedAt).TotalSeconds -lt $(if ($EngFails -ge 3) { 600 } else { 20 })) { return }
    $par = 0; try { $par = [UmRoute]::DiscordAudioPid(); if (-not $par) { $par = [UmRoute]::DiscordRootPid() } } catch {}
    if (-not $par) { return }
    $exe = Engine-Exe
    if (-not $exe) { if ($Eng.BuildError) { Write-Log 'engine' ('couldn''t build the engine: ' + $Eng.BuildError); $Eng.BuildError = ''; $script:EngFails = 3; $script:EngTriedAt = $now }; return }
    $script:EngTriedAt = $now
    $name = 'unmusique-' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
    [UmEngineLink]::Open($name)
    $r = [string][UmRoute]::LaunchUnder($par, $exe, ($name + ' ' + $PID))
    if ($r -like 'error*') {
        # the program that plays Discord's sound may not allow it; try Discord's main program
        $root = 0; try { $root = [UmRoute]::DiscordRootPid() } catch {}
        if ($root -and $root -ne $par) { $r2 = [string][UmRoute]::LaunchUnder($root, $exe, ($name + ' ' + $PID)); if ($r2 -notlike 'error*') { $r = $r2; $par = $root } }
    }
    if ($r -like 'error*') {
        Write-Log 'engine' ('couldn''t start the engine under Discord ' + $par + ': ' + $r + ' (Discord: ' + [UmRoute]::ProcTree('Discord') + ')')
        try { [UmEngineLink]::Close() } catch {}; $script:EngFails++; return
    }
    $script:EngPid = [int]$r; $script:EngParent = $par; $script:EngLaunchAt = $now
}

# older versions could put Voicemeeter's own program on a channel; undo that once (it plays its mix to your speakers)
$VmFreed = $false
function Free-Voicemeeter {
    foreach ($k in @($S.AppMap.Keys)) {
        if ([string]$k -match '^(voicemeeter|vbvoicemeeter|vb-?audio)') {
            try { [void][UmRoute]::SetAppOutput([string]$k, '') } catch {}
            $S.AppMap.Remove($k); Queue-Save; Write-Log 'channels' ('took ' + $k + ' off its channel (Voicemeeter plays to your speakers itself)')
        }
    }
}
# for the first 10 minutes with channels on, a snapshot of where sound is going goes in the log every 20 s
# (every output's level and every app's level on it), so problems can be traced
$DiagStart = [DateTime]::Now; $DiagAt = [DateTime]::MinValue
function Log-AudioDiag {
    if (-not $S.Channels -or -not $RouteOk) { return }
    $now = [DateTime]::Now
    if (($now - $DiagStart).TotalMinutes -gt 10 -or ($now - $DiagAt).TotalSeconds -lt 20) { return }
    $script:DiagAt = $now
    $rs = @(); foreach ($cn in $ChanRouted) { try { $st0 = [string][UmR]::Status($cn); if ($st0 -and $st0 -ne 'off') { $rs += ($cn + ':' + $st0) } } catch {} }
    $ma = ''; try { $ma = [UmRoute]::NameOfId([string][UmAudio]::MeterId) } catch {}
    $vp = ''; try { $vp = ' viz ' + ([UmRoute]::OutputPeak($MeterDev)).ToString('0.00', $inv) + '/' + ([UmAudio]::Peak()).ToString('0.00', $inv) } catch {}
    Write-Log 'diag' ('player ' + [string]$M.Proc + $vp + ' '  + $(if ($M.Playing) { ' playing' } else { ' paused' }) + '; stream ' + [bool]$S.StreamMode + '; meter ' + $ma + '; paths ' + ($rs -join ', ') + ';' + [UmRoute]::Diag())
}
function Chan-On([string]$cn) { if ($S.ChanOff -and $S.ChanOff[$cn]) { return $false }; return ((Is-Direct $cn) -or [bool][string]$S[('Route' + $cn)]) }
$DirVolSet = @{}
function Apply-DirectVolumes([switch]$Force) {
    if (-not $S.Channels -or -not $RouteOk) { return }
    foreach ($it in @(Get-ChanSessions)) {
        $cn = [string]$it.Chan; if (-not (Is-Direct $cn)) { continue }
        $pr = $S.Profiles[$cn]; $v = $(if ($pr.Mute) { 0.0 } else { [double]$pr.Vol * (Game-Comp $cn) })
        # its amp (Preamp) works as the app's own volume here (an app can't go above 100% this way; Game's amp is in
        # Equalizer APO while a game plays, so it isn't counted twice)
        if ($cn -ne 'Game' -and $pr.On) { $v *= [Math]::Min(1.0, (Pre-Pct ([double]$pr.Preamp)) / 100.0) }
        $k = $it.Proc.ToLowerInvariant()
        # the music app on the widget keeps the volume you give it there, unless its channel turns it down or mutes it
        if ($M.Proc -and $k -eq ([string]$M.Proc).ToLowerInvariant() -and $v -ge 0.999) { continue }
        if (-not $Force -and $DirVolSet.ContainsKey($k) -and [Math]::Abs([double]$DirVolSet[$k] - $v) -lt 0.001) { continue }
        try { if ([UmRoute]::SetAppVolume($it.Proc, [float]$v)) { $DirVolSet[$k] = $v } } catch {}
    }
}
function Chan-OfDevice([string]$dev) {
    foreach ($cn in $ChanApp) { if ($dev -and $dev -eq [string]$S[('Route' + $cn)]) { return $cn } }
    return ''
}
function Assign-App([string]$proc, [string]$cn) {
    if (-not (Load-Router)) { return $false }
    $dev = $(if ($cn -and -not (Is-Direct $cn)) { [string]$S[('Route' + $cn)] } else { Speaker-Target })
    # Browser rides Windows' default output, so a browser is sent to "default" (clearing any old pick that pinned it to
    # another cable), and follows the Browser cable from there
    # (while streaming, browsers follow Windows' default too, which is then your real speakers)
    if ($cn -eq 'Browser' -and ((Browser-Default) -or $S.StreamMode)) { $dev = '' }
    if ($cn -and -not $dev -and -not (Is-Direct $cn) -and $cn -ne 'Browser') { Set-Note ('Pick a cable for ' + $cn + ' first'); return $false }
    $n = [UmRoute]::SetAppOutput($proc, $dev)
    if ($n -lt 0) { Set-Note 'Windows didn''t let Unmusique move that app. Use App volume settings instead.'; try { Start-Process 'ms-settings:apps-volume' } catch {}; return $false }
    if ($n -eq 0) { Set-Note ($proc + ' isn''t running right now'); return $false }
    $S.AppMap[$proc.ToLowerInvariant()] = $cn; Queue-Save
    $wasDir = $DirVolSet.ContainsKey($proc.ToLowerInvariant()); $DirVolSet.Remove($proc.ToLowerInvariant())
    if (Is-Direct $cn) { Apply-DirectVolumes }
    elseif ($wasDir) { try { [void][UmRoute]::SetAppVolume($proc, [float]1.0) } catch {} }   # off a direct channel: its own volume back to full
    return $true
}
# apps with sound open right now: @{ Proc; Chan } (Chan '' = straight to your speakers / default)
function Get-ChanSessions {
    $list = @(); $seen = @{}
    if (-not (Load-Router)) { return $list }
    $act = @{}; foreach ($ln in @(Read-Sessions -OnlyPlaying)) { $act[[string]$ln] = $true }
    # an app can play to several places at once (Discord: voice on its Chat cable, notification sounds on the default).
    # Show the channel its sound really goes to: the one it belongs in if it's playing there, else any channel it's
    # playing into, else wherever its idle sound sits
    foreach ($ln in @(Read-Sessions)) {
        $pp = ([string]$ln).Split('|', 2); if ($pp.Count -ne 2) { continue }
        $pn = $pp[0]; if ($pn -in 'audiodg', 'powershell', 'Unmusique', 'svchost', 'explorer', 'ShellExperienceHost', 'SystemSettings') { continue }
        # Voicemeeter's own program plays its mix to your speakers: it's never moved onto a channel (that would loop)
        if ($pn -match '^(voicemeeter|vbvoicemeeter|vb-?audio)') { continue }
        $k = $pn.ToLowerInvariant()
        if (-not $seen.ContainsKey($k)) { $it = @{ Proc = $pn; Chan = ''; All = @() }; $seen[$k] = $it; $list += $it }
        $seen[$k].All += ,@((Chan-OfDevice $pp[1]), [bool]$act[[string]$ln])
    }
    foreach ($it in $list) {
        $k = $it.Proc.ToLowerInvariant()
        $want = $(if ($S.UserPicked -and $S.UserPicked.ContainsKey($k)) { [string]$S.UserPicked[$k] } else { Guess-Channel $it.Proc })
        if ($want -eq '*speakers') { $want = '' }
        $playing = @($it.All | Where-Object { $_[1] })
        $pick = $null
        # if any of its sound sits in the channel it belongs in, that's where it is (Discord keeps its voice on Chat
        # even while screen sharing opens extra streams elsewhere)
        if ($want) { foreach ($a in $it.All) { if ([string]$a[0] -eq $want -or ((Is-Direct $want) -and -not [string]$a[0])) { $pick = $want } } }
        if ($null -eq $pick) { foreach ($a in $playing) { if ($a[0] -and -not ([string]$a[0] -eq 'Browser' -and $playing.Count -gt 1)) { $pick = [string]$a[0]; break } } }
        if ($null -eq $pick -and $playing.Count) { $pick = [string]$playing[0][0] }
        if ($null -eq $pick) { $pick = [string]$it.All[0][0] }
        $it.OnCable = ($want -and (Is-Direct $want) -and @($it.All | Where-Object { [string]$_[0] -eq $want }).Count -gt 0)
        $it.Chan = $pick; $it.Remove('All')
    }
    return $list
}
# new apps get sorted into their channel automatically (games -> Game, Discord -> Chat, Spotify / browsers -> Media)
$AutoSorted = @{}
$SortTried = @{}
function Auto-SortApps([switch]$All) {
    if (-not $S.Channels -or -not $RouteOk) { return 0 }
    if (-not $S.UserPicked) { $S.UserPicked = @{} }
    $nSorted = 0
    foreach ($it in @(Get-ChanSessions)) {
        $key = $it.Proc.ToLowerInvariant()
        $want = $(if ($S.UserPicked.ContainsKey($key)) { [string]$S.UserPicked[$key] } else { Guess-Channel $it.Proc })
        $known = $S.UserPicked.ContainsKey($key)
        if ($want -eq '*speakers') { $want = ''; $known = $true }
        if ($want -and -not (Chan-On $want)) { continue }          # that channel is off
        if ([string]$it.Chan -eq [string]$want -and -not $it.OnCable) { continue }   # (a direct channel's app still on its old cable gets moved off it)
        if (-not $want -and -not $known) { continue }   # nothing known about it: leave it be
        # one try per app every 30 s: an app that sets its own output won't move, and that's fine
        if ($SortTried[$key] -and ([DateTime]::Now - $SortTried[$key]).TotalSeconds -lt 30) { continue }
        $SortTried[$key] = [DateTime]::Now
        if (Assign-App $it.Proc $want) { $nSorted++ }
    }
    if ($nSorted) { $SessSync.Kick = $true }
    return $nSorted
}
# put Discord's mic on the processed Mic: name the cable's recording end so it's easy to find
function Find-CableInput([string]$renderId) {
    $rn = Short-Name ([string][UmRoute]::NameOfId($renderId))
    $tok = ($rn -replace '\s+Input$', '').Trim()
    foreach ($i2 in @(Get-Inputs)) { $cn2 = (Short-Name $i2.Name) -replace '\s+Output$', ''; if ($cn2.Trim() -eq $tok) { return $i2.Id } }
    return ''
}
function Invoke-Renames($jobs) {
    $DevCache.OutAt = [DateTime]::MinValue; $DevCache.InAt = [DateTime]::MinValue
    $res = @(); foreach ($jb in $jobs) { $res += [string][UmRoute]::Rename($jb[0], $jb[1]) }
    if ($res -contains 'denied') {
        # Windows only lets an administrator rename sound devices: one permission prompt does it
        try {
            $csf = Join-Path $env:TEMP 'unmusique-route.cs'; [IO.File]::WriteAllText($csf, $routeCs)
            $outf = Join-Path $env:TEMP 'unmusique-rename.txt'; Remove-Item -LiteralPath $outf -ErrorAction SilentlyContinue
            $code = "Add-Type -Path '" + $csf + "'`r`n`$r = @()`r`n"
            foreach ($jb in $jobs) { $code += "`$r += [UmRoute]::Rename('" + ($jb[0] -replace "'", "''") + "', '" + $jb[1] + "')`r`n" }
            $code += "`$r -join ',' | Set-Content -Path '" + $outf + "'"
            $ps1 = Join-Path $env:TEMP 'unmusique-rename.ps1'; [IO.File]::WriteAllText($ps1, $code)
            [void](Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $ps1 + '"')) -Verb RunAs -PassThru -Wait)
            $res = @(([string](Get-Content -Path $outf -ErrorAction SilentlyContinue)).Split(','))
        } catch { $res = @('cancelled') }
    }
    return $res
}
# a cable's name says which channel it carries: "Unmusique Game Cable"
function Cable-NameFor([string]$cn) { return 'Unmusique ' + $(if ($ChanInfo[$cn]) { $ChanInfo[$cn].Label } else { $cn }) + ' Cable' }
function Rename-Channel([string]$cn) {
    $id = [string]$S[('Route' + $cn)]; if (-not $id -or -not (Load-Router)) { return }
    $nm = Cable-NameFor $cn
    $jobs = @(,@($id, $nm)); $cin = Find-CableInput $id; if ($cin) { $jobs += ,@($cin, $nm) }
    $res = @(Invoke-Renames $jobs)
    $ok = (@($res | Where-Object { $_ -ne 'ok' }).Count -eq 0)
    Set-Note $(if ($ok) { 'Renamed to "' + $nm + '". Apps may need a restart to show the new name.' } elseif ($res -contains 'cancelled') { 'Renaming was cancelled' } else { 'Couldn''t rename it (' + ($res -join ', ') + '). You can rename it in Windows sound settings.' })
    Refresh-PerApp
}
# every cable at once: each one named for the channel it carries, the rest "Unmusique Spare Cable 1, 2..."
function Get-CableRenameJobs {
    $byId = @{}; foreach ($cn in $ChanList) { $rid = [string]$S[('Route' + $cn)]; if ($rid -and -not $byId.ContainsKey($rid)) { $byId[$rid] = $cn } }
    $jobs = @(); $spare = 0; $list = @()
    foreach ($c in @(Get-Cables)) {
        if ($S.MutedSpares.ContainsKey($c.Id)) { continue }   # real hardware used as a cable keeps its own name
        if ($byId.ContainsKey($c.Id)) { $nm = Cable-NameFor $byId[$c.Id] } else { continue }
        $cin = Find-CableInput $c.Id
        if ((Short-Name $c.Name) -ne $nm) { $jobs += ,@($c.Id, $nm) }
        if ($cin -and (Short-Name ([string][UmRoute]::NameOfId($cin))) -ne $nm) { $jobs += ,@($cin, $nm) }
        $list += $nm
    }
    return @{ Jobs = $jobs; List = $list }
}
function Rename-AllCables([switch]$Quiet) {
    if (-not (Load-Router)) { return }
    $rj = Get-CableRenameJobs; $jobs = @($rj.Jobs); $list = @($rj.List)
    if (-not $jobs.Count) { if (-not $Quiet) { Set-Note 'Your cables already have their Unmusique names' }; return }
    $res = @(Invoke-Renames $jobs)
    $bad = @($res | Where-Object { $_ -ne 'ok' })
    $DevCache.OutAt = [DateTime]::MinValue; $DevCache.InAt = [DateTime]::MinValue
    if (-not $bad.Count) { $script:ManualPick = @{} }
    if ($bad.Count) { $S.NameSkip = (@($jobs | ForEach-Object { $_[0] + '=' + $_[1] }) -join ';'); Queue-Save } else { $S.NameSkip = '' }
    if (-not $bad.Count) { Set-Note ('Named ' + $list.Count + ' cables: ' + ($list -join ', ') + '. Apps may need a restart to show the new names.') }
    elseif ($res -contains 'cancelled') { Set-Note 'Renaming was cancelled' }
    else { Set-Note ('Some cables couldn''t be renamed (' + (($bad | Select-Object -Unique) -join ', ') + ')'); Write-Log 'cables' ('rename: ' + ($res -join ',')) }
    Refresh-PerApp
}
# cables are named for their channels by themselves whenever a channel's cable doesn't have its name yet
# (Windows' admin prompt is the only step; if it's turned down, Unmusique doesn't ask again for the same cables)
function Auto-NameCables {
    if (-not $S.Channels -or $CableJob.Busy -or -not (Load-Router)) { return }
    $rj = Get-CableRenameJobs; $jobs = @($rj.Jobs); if (-not $jobs.Count) { return }
    $sig = (@($jobs | ForEach-Object { $_[0] + '=' + $_[1] }) -join ';')
    if ($sig -eq [string]$S.NameSkip) { return }
    Rename-AllCables -Quiet
}
# once the cables are there: channels on, each channel gets its cable, the paths start, and the apps playing now
# go to their channel (games to Game, Spotify to Spotify). Nothing for the user to press.
function Finish-CableSetup {
    $S.Channels = $true; $S.AutoSort = $true; Queue-Save
    if (-not (Load-Router)) { return 0 }
    $n0 = Auto-AssignCables -Force
    try { Update-Routes } catch {}
    try { [void](Auto-SortApps -All) } catch {}
    return $n0
}
function Check-RenamePending {
    if (-not $S.RenamePending -or $CableJob.Busy) { return }
    if (@(Get-MissingCables).Count) { return }
    [void](Finish-CableSetup)
    if (@($ChanRouted | Where-Object { -not [string]$S[('Route' + $_)] }).Count) { return }
    $S.RenamePending = $false; Queue-Save
    $n0 = Finish-CableSetup
    $CableJob.Result = 'Your cables are ready and Game, Chat, Spotify, Browser and Mic are on.'
    Refresh-PerApp
    # finish naming them in Windows (the admin prompt you'd expect from the install you started)
    Auto-NameCables
}
# every few seconds: keep paths running, follow device changes, sort new apps
$CableIdsSeen = $null
$ChanTick = 0
$chanTimer = New-Object Windows.Threading.DispatcherTimer
$chanTimer.Interval = [TimeSpan]::FromSeconds(3)
$chanTimer.Add_Tick({ try {
    if (-not $S.Channels) {
        # kept simple: an app that starts up still pinned to one of Unmusique's cables goes back to your speakers
        $script:ChanTick++
        if ($RouteOk -and $ChanTick % 4 -eq 0) { try { Release-Ours } catch {} }
        return
    }
    Update-Routes
    # a new cable showed up: give it to its empty channel (a channel you switched Off stays off)
    if (Sync-RoutesToNames) { if ($S.View -eq 'AppEq') { Refresh-PerApp } }
    $ids0 = (@(Get-Cables | ForEach-Object { $_.Id }) | Sort-Object) -join ','
    if ($ids0 -ne $CableIdsSeen) {
        $newOnes = $true; $script:CableIdsSeen = $ids0   # first look this session counts too (channels you switched Off stay off)
        if ($newOnes -and @($ChanRouted | Where-Object { -not [string]$S[('Route' + $_)] }).Count) { try { [void](Auto-AssignCables) } catch {} }
        # first look this session, or the cables changed: make sure they carry their channel names
        $chanTimer.Stop(); try { Auto-NameCables } catch {} finally { $chanTimer.Start() }
    }
    $script:ChanTick++
    if ($ChanTick % 4 -eq 0) { Release-StrayApps }
    if ($S.AutoSort) { [void](Auto-SortApps) }
    else {
        # sorting off: still take apps of a direct channel off its old cable (that cable is what adds the delay)
        foreach ($it in @(Get-ChanSessions | Where-Object { $_.OnCable })) {
            $k = $it.Proc.ToLowerInvariant()
            if ($SortTried[$k] -and ([DateTime]::Now - $SortTried[$k]).TotalSeconds -lt 30) { continue }
            $SortTried[$k] = [DateTime]::Now; [void](Assign-App $it.Proc ([string]$it.Chan))
        }
    }
    try { Apply-DirectVolumes -Force:($ChanTick % 3 -eq 0) } catch {}   # every ~9 s again, for streams an app opens later (joining a call)
    foreach ($cn in $ChanApp) {
        $cab = [string]$S[('Route' + $cn)]
        if (-not $cab -or -not $S.MutedSpares.ContainsKey($cab)) { $SpareQuiet.Remove($cn); continue }
        $playing = $false; try { $playing = (@([UmRoute]::AppsOn($cab)).Count -gt 0) } catch {}
        if ($playing -and [double][UmR]::Peak($cn) -lt 0.0005) { if (-not $SpareQuiet[$cn]) { $SpareQuiet[$cn] = [DateTime]::Now } } else { $SpareQuiet.Remove($cn) }
    }
    if ($S.View -eq 'AppEq' -and $PerAppUI.Count) { Update-PerAppStatus }
} catch {} })
$renameTimer = New-Object Windows.Threading.DispatcherTimer; $renameTimer.Interval = [TimeSpan]::FromSeconds(4)
$renameTimer.Add_Tick({ if (-not $S.RenamePending) { $renameTimer.Stop(); return }; try { Check-RenamePending } catch {} })
$renameTimer.Start()
$chanTimer.Start()

# ---- more cables: how many there are, how many channels need, and every way to get more
$CableSources = @(
    @('VB-CABLE', 'Free. Carries your Mic.', 'https://vb-audio.com/Cable/', '^CABLE (Input|Output)|VB-Audio Virtual Cable'),
    @('Voicemeeter Banana', 'Free. Its cables carry Game, Chat, Spotify and Browser.', 'https://vb-audio.com/Voicemeeter/banana.htm', 'Voicemeeter'))
# ---- "Download all cables": fetches every free cable from VB-Audio's own site and installs them in one go
# (one admin prompt). A+B and C+D are pay-what-you-want, so those only open VB-Audio's shop.
$CablePaidUrls = @()
$CableJob = [hashtable]::Synchronized(@{ Busy = $false; Step = ''; Done = $false; Ok = @(); Fail = @(); Error = ''; Phase = ''; Root = ''; Result = ''; Renamed = ''; Assigned = 0; Skipped = @() })
$CableFree = @(
    @{ Name = 'VB-CABLE'; Page = 'https://vb-audio.com/Cable/'; Rx = 'https://download\.vb-audio\.com/Download_CABLE/VBCABLE_Driver_Pack\d+\.zip'; Fallback = 'https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack46.zip'; Exe = 'VBCABLE_Setup_x64.exe|VBCABLE_Setup.exe'; Args = '-i -h'; Match = '^CABLE (Input|Output)|VB-Audio Virtual Cable|Hi-?Fi Cable' },
    @{ Name = 'Voicemeeter Banana'; Page = 'https://vb-audio.com/Voicemeeter/banana.htm'; Rx = 'https://download\.vb-audio\.com/Download_CABLE/VoicemeeterSetup_v\d+\.zip'; Fallback = 'https://download.vb-audio.com/Download_CABLE/VoicemeeterSetup_v2134.zip'; Exe = 'VoicemeeterProSetup.exe|VoicemeeterSetup.exe|*Setup*.exe'; Args = ''; Match = 'Voicemeeter' })
# what's already on this PC: any of its sound devices (playback or recording, even if switched off in Windows),
# or its entry in Windows' installed programs
$CableReg = @{ 'VB-CABLE' = 'VB:Audio Virtual Cable|VB-Audio Virtual Cable$|^VB-CABLE|Hi-?Fi Cable'; 'Hi-Fi Cable' = 'Hi-?Fi Cable'; 'Voicemeeter Banana' = 'Voicemeeter'; 'VB-CABLE A+B' = 'Cable A\+B|CABLE-A'; 'VB-CABLE C+D' = 'Cable C\+D|CABLE-C' }
$CableNameCache = @{ At = [DateTime]::MinValue; Names = @() }
function Get-InstalledCableNames {
    if (([DateTime]::Now - $CableNameCache.At).TotalSeconds -lt 60) { return $CableNameCache.Names }
    $names = @()
    try { $names += @(Get-Outputs | ForEach-Object { $_.Name }); $names += @(Get-Inputs | ForEach-Object { $_.Name }) } catch {}
    foreach ($rk in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        try { $names += @(Get-ItemProperty -Path $rk -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } | ForEach-Object { [string]$_.DisplayName }) } catch {}
    }
    # devices that are installed but switched off still have their name in the MMDevices list
    try {
        foreach ($dk in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture') {
            foreach ($d in @(Get-ChildItem -Path $dk -ErrorAction SilentlyContinue)) {
                $pp0 = Get-ItemProperty -Path (Join-Path $d.PSPath 'Properties') -ErrorAction SilentlyContinue
                if ($pp0) { $names += [string]$pp0.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'; $names += [string]$pp0.'{a45c254e-df1c-4efd-8020-67d146a850e0},2' }
            }
        }
    } catch {}
    $CableNameCache.Names = @($names | Where-Object { $_ }); $CableNameCache.At = [DateTime]::Now
    return $CableNameCache.Names
}
function Test-CableInstalled([string]$name, $names) {
    $src = @($CableFree | Where-Object { $_.Name -eq $name } | Select-Object -First 1)
    $rx = @(); if ($src.Count) { $rx += $src[0].Match }; if ($CableReg[$name]) { $rx += $CableReg[$name] }
    foreach ($r0 in $rx) { if (@($names | Where-Object { $_ -match $r0 }).Count) { return $true } }
    return $false
}
# where the cables stand: Ready = Windows has it on and Unmusique can use it; NotOn = installed but not on yet (restart)
function Get-CableState {
    $kinds = @{}; foreach ($c in @(Get-Cables)) { $kinds[(Cable-Kind ($c.Name + ' ' + $c.Iface))] = $true }
    $names = @(Get-InstalledCableNames)
    $st = @{ Ready = @(); NotOn = @(); Missing = @() }
    foreach ($c in $CableFree) {
        $kd = $(if ($c.Name -eq 'VB-CABLE') { 'vb' } else { 'vm' })
        # a cable only matters if a channel you use needs it (switch Mic off and VB-CABLE isn't needed)
        $users = @($(if ($kd -eq 'vb') { 'Mic' } else { 'Game', 'Chat', 'Media', 'Browser' }) | Where-Object { -not ($S.ChanOff -and $S.ChanOff[$_]) -and -not (Is-Direct $_) })
        if ($kinds[$kd]) { $st.Ready += $c.Name }
        elseif (-not $users.Count) { $st.Ready += $c.Name }
        elseif (Test-CableInstalled $c.Name $names) { $st.NotOn += $c.Name } else { $st.Missing += $c.Name }
    }
    return $st
}
# a boot id: when Windows last started (to the minute)
function Get-BootId { $up = [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency; return [DateTime]::Now.AddSeconds(-$up).ToString('yyyyMMddHHmm') }
# installed but not on: ask for a restart (orange, like the update prompt). Asked once per start of Windows: if the
# cable still isn't on after a restart, the Channels page says how to switch it on instead of asking again
function Check-RestartNeeded {
    if ($CableJob.Busy) { return }
    # never nag: only after Download all installed something that Windows hasn't switched on yet, and only with
    # channels on. Anything else (a cable you turned off, one installed some other way) never asks for a restart.
    if (-not $S.Channels -or -not $S.RebootFor) {
        $script:RestartAsk = $false
        if ($UpdState -in 'reboot', 'rebootarm') { Hide-UpdatePill }
        return
    }
    $st = Get-CableState
    $need = ($st.NotOn.Count -gt 0)
    $thisBoot = $false
    if ($S.RebootFor) { try { $thisBoot = ([Math]::Abs(([DateTime]::ParseExact([string]$S.RebootFor, 'yyyyMMddHHmm', $inv) - [DateTime]::ParseExact((Get-BootId), 'yyyyMMddHHmm', $inv)).TotalMinutes) -le 2) } catch {} }
    if (-not $need -or -not $thisBoot) { $S.RebootFor = ''; Queue-Save }
    $script:RestartAsk = ($need -and $thisBoot)
    if ($RestartAsk -and $UpdState -in '', 'done') { Show-UpdatePill 'reboot' }
    elseif (-not $RestartAsk -and $UpdState -in 'reboot', 'rebootarm') { Hide-UpdatePill }
}
$RestartAsk = $false
function Restart-ForCables {
    Write-Log 'cables' 'restarting the PC to finish the cables'
    $S.RenamePending = $true
    try { Save-State } catch {}
    try { Start-Process -FilePath 'shutdown.exe' -ArgumentList @('/r', '/t', '5', '/c', 'Unmusique: restarting to finish setting up your audio channels') -WindowStyle Hidden } catch { Set-Note 'Couldn''t restart. Restart your PC from the Start menu.' }
}
function Get-MissingCables {
    $names = @(Get-InstalledCableNames)
    return @($CableFree | Where-Object { -not (Test-CableInstalled $_.Name $names) })
}
function Start-CableInstall {
    if ($CableJob.Busy) { return }
    $inst0 = @(Get-InstalledCableNames)
    $miss = @($CableFree | Where-Object { -not (Test-CableInstalled $_.Name $inst0) })
    $script:CablePaidUrls = @()
    $CableJob.Ok = @(); $CableJob.Fail = @(); $CableJob.Error = ''; $CableJob.Result = ''; $CableJob.Renamed = ''
    if (-not $miss.Count) {
        # nothing to download: just get the channels set up with what's there
        $S.NameSkip = ''; $n0 = Finish-CableSetup; Auto-NameCables
        $left = @($ChanRouted | Where-Object { -not [string]$S[('Route' + $_)] } | ForEach-Object { $ChanInfo[$_].Label })
        $CableJob.Result = $(if (-not $left.Count) { 'All set: Game, Chat, Spotify, Browser and Mic are on.' } else { 'Set up ' + $n0 + ' channels. ' + ($left -join ', ') + ' still need' + $(if ($left.Count -eq 1) { 's' } else { '' }) + ' a cable that Windows has switched on: restart your PC (or enable it in Sound settings) and Unmusique finishes by itself.' })
        if ($left.Count) { $S.RenamePending = $true; Queue-Save; $renameTimer.Start() }
        Refresh-PerApp; return
    }
    $CableJob.Busy = $true; $CableJob.Done = $false; $CableJob.Phase = 'download'; $CableJob.Step = 'Getting ready...'; $CableJob.Skipped = @($CableFree | Where-Object { Test-CableInstalled $_.Name $inst0 } | ForEach-Object { $_.Name })
    $CableJob.Root = Join-Path $env:TEMP ('Unmusique-cables-' + [DateTime]::Now.ToString('yyyyMMddHHmmss'))
    $cps = [powershell]::Create()
    [void]$cps.AddScript({
        param($job, $list, $routeSrc)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $root = $job.Root
            [void](New-Item -ItemType Directory -Path $root -Force)
            [IO.File]::WriteAllText((Join-Path $root 'route.cs'), $routeSrc)
            $wc = New-Object Net.WebClient; $wc.Headers['User-Agent'] = 'Mozilla/5.0 Unmusique'
            $pages = @{}; $plan = @(); $k = 0
            foreach ($c in $list) {
                $k++; $job.Step = 'Downloading ' + $c.Name + ' (' + $k + ' of ' + $list.Count + ')'
                $url = $c.Fallback
                try { if (-not $pages[$c.Page]) { $pages[$c.Page] = $wc.DownloadString($c.Page) }; $mm = [regex]::Match($pages[$c.Page], $c.Rx); if ($mm.Success) { $url = $mm.Value } } catch {}
                try {
                    $dir = Join-Path $root ($c.Name -replace '[^A-Za-z0-9]', '')
                    $zip = $dir + '.zip'
                    $wc.DownloadFile($url, $zip)
                    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dir)
                    $exe = $null
                    foreach ($pat in $c.Exe.Split('|')) { $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter $pat -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'uninst' } | Select-Object -First 1; if ($exe) { break } }
                    if (-not $exe) { throw 'no setup program in the download' }
                    # only run it if it really is VB-Audio's, signed and untouched
                    $sig = Get-AuthenticodeSignature -LiteralPath $exe.FullName
                    if ([string]$sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch 'Burel|VB-Audio') { throw ('the setup program isn''t signed by VB-Audio (' + $sig.Status + ')') }
                    $plan += ,@($c.Name, $exe.FullName, $dir)
                } catch { $job.Fail += ($c.Name + ': ' + $_.Exception.Message) }
            }
            if ($plan.Count) {
                $job.Phase = 'install'; $job.Step = 'Installing ' + (@($plan | ForEach-Object { $_[0] }) -join ', ') + '...'
                # one admin script does everything: trusts VB-Audio's driver signature just for these installs (so Windows
                # doesn't stop to ask), runs each setup silently, takes the trust back off, then names the cables
                $q = { param($x) "'" + ($x -replace "'", "''") + "'" }
                $Lns = @('$ErrorActionPreference = ''Continue''', ('$root = ' + (& $q $root)), '$added = @()')
                $Lns += '$store = New-Object Security.Cryptography.X509Certificates.X509Store(''TrustedPublisher'', ''LocalMachine''); $store.Open(''ReadWrite'')'
                foreach ($p in $plan) {
                    $Lns += 'foreach ($cat in @(Get-ChildItem -LiteralPath ' + (& $q $p[2]) + ' -Recurse -Filter *.cat -ErrorAction SilentlyContinue)) { try { $c0 = (Get-AuthenticodeSignature -LiteralPath $cat.FullName).SignerCertificate; if ($c0 -and $c0.Subject -match ''Burel|VB-Audio'' -and -not @($store.Certificates | Where-Object { $_.Thumbprint -eq $c0.Thumbprint }).Count) { $store.Add($c0); $added += $c0 } } catch {} }'
                }
                foreach ($p in $plan) { $Lns += 'try { $pr = Start-Process -FilePath ' + (& $q $p[1]) + ' -ArgumentList ''-i -h'' -WorkingDirectory ' + (& $q (Split-Path $p[1])) + ' -PassThru -Wait; Add-Content -LiteralPath (Join-Path $root ''results.txt'') -Value (' + (& $q $p[0]) + ' + ''|'' + $pr.ExitCode) } catch { Add-Content -LiteralPath (Join-Path $root ''results.txt'') -Value (' + (& $q $p[0]) + ' + ''|failed'') }' }
                $Lns += 'foreach ($c0 in $added) { try { $store.Remove($c0) } catch {} }; $store.Close()'
                $Lns += 'Set-Content -LiteralPath (Join-Path $root ''installed.flag'') -Value ''1'''
                # wait for Unmusique to say what each new cable should be called (up to 2 minutes)
                $Lns += '$rf = Join-Path $root ''rename.txt''; $t0 = [DateTime]::Now; while (-not (Test-Path -LiteralPath $rf) -and ([DateTime]::Now - $t0).TotalSeconds -lt 120) { Start-Sleep -Milliseconds 400 }'
                $Lns += 'if (Test-Path -LiteralPath $rf) { $r = @(); try { Add-Type -Path (Join-Path $root ''route.cs''); foreach ($ln in @(Get-Content -LiteralPath $rf)) { $pp = $ln.Split(''|''); if ($pp.Count -eq 2) { $r += [UmRoute]::Rename($pp[0], $pp[1]) } } } catch { $r += (''error: '' + $_.Exception.Message) }; Set-Content -LiteralPath (Join-Path $root ''renamed.txt'') -Value ($r -join '','') }'
                $inst = Join-Path $root 'install.ps1'
                [IO.File]::WriteAllText($inst, ($Lns -join "`r`n"), (New-Object Text.UTF8Encoding $true))
                try {
                    $pr = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $inst + '"')) -Verb RunAs -WindowStyle Hidden -PassThru
                    $pr.WaitForExit()
                    $rt = Join-Path $root 'results.txt'
                    foreach ($ln in @(Get-Content -LiteralPath $rt -ErrorAction SilentlyContinue)) { $pp = ([string]$ln).Split('|'); if ($pp[1] -eq 'failed') { $job.Fail += ($pp[0] + ': the setup didn''t run') } else { $job.Ok += $pp[0] } }
                } catch { $job.Error = 'Windows'' admin prompt was turned down, so nothing was installed.' }
            }
        } catch { $job.Error = $_.Exception.Message }
        $job.Done = $true
    }).AddArgument($CableJob).AddArgument($miss).AddArgument($routeCs)
    [void]$cps.BeginInvoke()
    $cableTimer.Start()
    Refresh-PerApp
}
# give the empty channels a cable each: Mic gets one with a recording end (VB-CABLE / Hi-Fi), the rest in order
# a cable named for a channel ("Unmusique Chat Cable") belongs to that channel: that's the name you pick in Discord
# or a game, so Unmusique follows it (a cable you just picked by hand on the Channels page waits for its new name)
function Sync-RoutesToNames {
    if (-not $S.Channels -or -not (Load-Router)) { return $false }
    if (-not $ManualPick) { $script:ManualPick = @{} }
    $changed = $false
    foreach ($c in @(Get-Cables)) {
        $sn = Short-Name $c.Name
        foreach ($cn in $ChanRouted) {
            if ($sn -ne (Cable-NameFor $cn)) { continue }
            if ($S.ChanOff -and $S.ChanOff[$cn]) { continue }
            if ($ManualPick[$cn] -or $ManualPick[$c.Id]) { continue }
            if (-not (Cable-Fits $cn $c)) { continue }
            if ([string]$S[('Route' + $cn)] -eq $c.Id) { continue }
            foreach ($on in $ChanRouted) { if ($on -ne $cn -and [string]$S[('Route' + $on)] -eq $c.Id) { $S[('Route' + $on)] = '' } }
            $S[('Route' + $cn)] = $c.Id; $changed = $true
            Write-Log 'channels' ($cn + ' now uses ' + $sn + ', the cable named for it')
        }
    }
    if ($changed) { Queue-Save; try { Update-Routes } catch {}; try { Refresh-Channels } catch {} }
    return $changed
}
$ManualPick = @{}
function Auto-AssignCables([switch]$Force) {
    [void](Sync-RoutesToNames)
    if ($Force) { $S.ChanOff = @{} }
    if (-not (Load-Router)) { return 0 }
    $used = @{}; foreach ($cn in $ChanRouted) { $rid = [string]$S[('Route' + $cn)]; if ($rid) { $used[$rid] = $true } }
    $cabsAll = @(Get-Cables)
    $n = 0
    foreach ($cn in 'Mic', 'Game', 'Media', 'Chat', 'Browser') {
        if ([string]$S[('Route' + $cn)]) { continue }
        if (-not $Force -and $S.ChanOff -and $S.ChanOff[$cn]) { continue }   # you switched it off
        $fit = @($cabsAll | Where-Object { -not $used[$_.Id] -and (Cable-Fits $cn $_) })
        # Voicemeeter's main input for Game, its AUX input for Spotify
        $pref = @()
        if ($cn -eq 'Game') { $pref = @($fit | Where-Object { ($_.Name + ' ' + $_.Iface) -notmatch 'AUX|VAIO ?[2-5]|In [2-5]' }) }
        elseif ($cn -eq 'Media') { $pref = @($fit | Where-Object { ($_.Name + ' ' + $_.Iface) -match 'AUX' }) }
        elseif ($cn -eq 'Chat') { $pref = @($fit | Where-Object { ($_.Name + ' ' + $_.Iface) -match 'VAIO ?3|In 3' }) }
        elseif ($cn -eq 'Browser') { $pref = @($fit | Where-Object { ($_.Name + ' ' + $_.Iface) -match 'VAIO ?4|In 4' }) }
        $pick = @(@($pref) + @($fit) | Select-Object -First 1)
        if (-not $pick.Count) { continue }
        $S[('Route' + $cn)] = $pick[0].Id; $used[$pick[0].Id] = $true; $n++
    }
    # nothing fitted: write down what Windows has, so a problem can be found from the log
    if (-not $n -and @($ChanRouted | Where-Object { -not [string]$S[('Route' + $_)] }).Count) {
        $lst0 = 'no cable fits; outputs: ' + ((@(Get-Outputs) | ForEach-Object { $_.Name + ' [' + $_.Iface + ']' }) -join '; ')
        if ($lst0 -ne $script:LastFitLog) { $script:LastFitLog = $lst0; Write-Log 'cables' $lst0 }
    }
    if ($n) { Queue-Save; try { Update-Routes } catch {} }
    return $n
}
$cableTimer = New-Object Windows.Threading.DispatcherTimer
$cableTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$CableWaitFrom = [DateTime]::MinValue
$cableTimer.Add_Tick({ try {
    $root = [string]$CableJob.Root
    # installs finished (admin script still waiting): wait for Windows to show the new cables, set the channels up, send the names
    if ($CableJob.Phase -eq 'install' -and $root -and (Test-Path -LiteralPath (Join-Path $root 'installed.flag'))) {
        if ($CableWaitFrom -eq [DateTime]::MinValue) { $script:CableWaitFrom = [DateTime]::Now; $CableJob.Step = 'Setting up your channels...' }
        $CableNameCache.At = [DateTime]::MinValue
        $stillMissing = @(Get-MissingCables).Count
        if ($stillMissing -and ([DateTime]::Now - $CableWaitFrom).TotalSeconds -lt 25) { return }
        $CableJob.Assigned = Finish-CableSetup
        $rj = Get-CableRenameJobs
        $txt = @($rj.Jobs | ForEach-Object { $_[0] + '|' + $_[1] })
        [IO.File]::WriteAllLines((Join-Path $root 'rename.txt'), [string[]]$txt)
        $CableJob.Renamed = ($rj.List -join ', ')
        $CableJob.Phase = 'naming'; $CableJob.Step = 'Naming your cables...'
        $script:CableWaitFrom = [DateTime]::MinValue
        Refresh-PerApp
        return
    }
    if (-not $CableJob.Done) { if ($S.View -eq 'AppEq' -and $PerAppUI.CableStep) { $PerAppUI.CableStep.Text = [string]$CableJob.Step } ; return }
    $cableTimer.Stop(); $CableJob.Busy = $false; $CableNameCache.At = [DateTime]::MinValue
    if ($CableJob.Fail.Count) { Write-Log 'cables' ($CableJob.Fail -join '; ') }
    if ($CableJob.Error) { Write-Log 'cables' $CableJob.Error }
    $named = $false
    if ($root) { $rn = [string](Get-Content -LiteralPath (Join-Path $root 'renamed.txt') -ErrorAction SilentlyContinue); $named = ($rn -and -not @($rn.Split(',') | Where-Object { $_ -and $_ -ne 'ok' }).Count) }
    $sum = @()
    if ($CableJob.Ok.Count) { $sum += ('Installed ' + ($CableJob.Ok -join ', ') + '.') }
    if (@($CableJob.Skipped).Count) { $sum += ('Already had ' + (@($CableJob.Skipped) -join ', ') + '.') }
    if ($CableJob.Assigned) { $sum += ('Turned on ' + $CableJob.Assigned + ' channels' + $(if ($named -and $CableJob.Renamed) { ' and named the cables (' + $CableJob.Renamed + ')' } else { '' }) + '. Games and Spotify are already sorted into them.') }
    if ($CableJob.Fail.Count) { $sum += ('Couldn''t get ' + ($CableJob.Fail -join '; ') + '.') }
    if ($CableJob.Error) { $sum += $CableJob.Error }
    if ($CableJob.Ok.Count -and @((Get-CableState).NotOn).Count) { $sum += 'Restart your PC to switch the new cables on. Unmusique finishes the rest by itself.'; $S.RenamePending = $true; Queue-Save; $renameTimer.Start() }
    if ($CableJob.Ok.Count) { try { [void](Finish-CableSetup) } catch {} }
    $CableJob.Result = ($sum -join ' ')
    try { $S.RebootFor = $(if ($CableJob.Ok.Count -and @((Get-CableState).NotOn).Count) { Get-BootId } else { '' }); Queue-Save; Check-RestartNeeded } catch {}
    Set-Note $(if ($CableJob.Ok.Count) { 'Cables installed' } else { 'No cables were installed' })
    Refresh-PerApp
} catch { Write-Log 'cables' $_.Exception.Message } })
function Add-MoreCables($into, $cables, $outs) {
    # only the channels you use count: one you switched Off isn't "missing"
    $used = @($ChanRouted | Where-Object { -not ($S.ChanOff -and $S.ChanOff[$_]) -or [string]$S[('Route' + $_)] })
    $ready = @($used | Where-Object { [string]$S[('Route' + $_)] -or (Is-Direct $_) }).Count
    $offN = 0
    $in = New-GreenCard $into 'CABLES'
    $hg = New-Object Windows.Controls.Grid
    [void]$hg.Children.Add((New-GreenText ([string]$ready + ' of ' + $used.Count + ' channels ready') '#ECECF2' 13 $true))
    $bar = New-Object Windows.Controls.Grid; $bar.Height = 6; $bar.Margin = New-Object Windows.Thickness(0, 26, 0, 0); $bar.VerticalAlignment = 'Top'
    $tr = New-Object Windows.Controls.Border; $tr.CornerRadius = New-Object Windows.CornerRadius(3); $tr.Background = Brush '#203DDC84'
    $fl = New-Object Windows.Controls.Border; $fl.CornerRadius = New-Object Windows.CornerRadius(3); $fl.Background = Brush $PerAppGreen.Hot; $fl.HorizontalAlignment = 'Left'
    $fl.Width = 260 * [Math]::Min(1.0, $ready / [double][Math]::Max(1, $used.Count))
    [void]$bar.Children.Add($tr); [void]$bar.Children.Add($fl); [void]$hg.Children.Add($bar)
    [void]$in.Children.Add($hg)
    # one button does everything
    $cst = Get-CableState
    $mode0 = $(if ($CableJob.Busy) { 'busy' } elseif ($cst.Missing.Count) { 'download' } elseif ($cst.NotOn.Count) { $(if ($RestartAsk) { 'restart' } else { 'off' }) } elseif ($ready -lt $used.Count) { 'setup' } else { 'done' })
    $orange = ($mode0 -in 'restart', 'off')
    $dl = New-Object Windows.Controls.Border; $dl.CornerRadius = New-Object Windows.CornerRadius(12); $dl.Padding = New-Object Windows.Thickness(14, 9, 14, 9); $dl.Margin = New-Object Windows.Thickness(0, 10, 0, 4)
    $dl.Cursor = [Windows.Input.Cursors]::Hand; $dl.Tag = $mode0
    $dl.Background = Brush $(if ($mode0 -eq 'busy') { $PerAppGreen.Bg } elseif ($orange) { '#FF9F43' } else { $PerAppGreen.Hot })
    $dsp = New-Object Windows.Controls.StackPanel
    $ink = $(if ($mode0 -eq 'busy') { $PerAppGreen.Text } elseif ($orange) { '#2A1400' } else { '#06200F' })
    $ink2 = $(if ($mode0 -eq 'busy') { '#8FA597' } elseif ($orange) { '#4A2A08' } else { '#0E3A20' })
    $t1 = New-GreenText $(switch ($mode0) { 'busy' { 'Installing cables...' } 'download' { 'Download all' } 'restart' { $(if ($CardArm) { 'Click again to restart now' } else { 'Restart your PC to finish' }) } 'off' { 'Switch the cables on' } 'setup' { 'Set up channels' } default { 'All set' } }) $ink 13 $true
    $t2 = New-GreenText $(switch ($mode0) {
            'busy' { [string]$CableJob.Step }
            'download' { 'Installs ' + ($cst.Missing -join ' and ') + ', then sets up Game, Chat, Spotify, Browser and Mic by itself. Free, all in one go' }
            'restart' { $(if ($CableJob.Busy) { '' } elseif ($CardArm) { 'Save anything you''re working on first' } else { ($cst.NotOn -join ' and ') + ' installed. Windows switches ' + $(if ($cst.NotOn.Count -gt 1) { 'them' } else { 'it' }) + ' on after a restart, then Unmusique finishes by itself' }) }
            'off' { ($cst.NotOn -join ' and ') + ' is installed but switched off in Windows. Click to open Sound settings and enable it' }
            'setup' { 'Everything''s downloaded. Gives each channel its cable and turns it on' }
            default { 'Game, Chat, Spotify and Browser run on Voicemeeter, Mic on VB-CABLE' } }) $ink2 10.5 $false
    [void]$dsp.Children.Add($t1); [void]$dsp.Children.Add($t2); $dl.Child = $dsp
    $PerAppUI.CableStep = $(if ($CableJob.Busy) { $t2 } else { $null })
    $dl.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true
        switch ([string]$src.Tag) {
            'download' { Do-PerApp 'getall' }
            'setup' { Do-PerApp 'getall' }
            'restart' { if ($CardArm) { $script:CardArm = $false; Restart-ForCables } else { $script:CardArm = $true; $cardArmTimer.Stop(); $cardArmTimer.Start(); Refresh-PerApp } }
            'off' { try { Start-Process 'mmsys.cpl' } catch {} }
        } })
    [void]$in.Children.Add($dl)
    if (-not $CableJob.Busy -and $CableJob.Result -and $mode0 -ne 'done') { $rs = New-GreenText ([string]$CableJob.Result) '#BFEBCF' 11 $false; $rs.Margin = New-Object Windows.Thickness(2, 4, 0, 6); [void]$in.Children.Add($rs) }
    foreach ($src in $CableSources) {
        $nm1 = $src[0]
        $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
        $tx2 = New-Object Windows.Controls.StackPanel; $tx2.Margin = New-Object Windows.Thickness(0, 0, 96, 0)
        [void]$tx2.Children.Add((New-GreenText $nm1 '#DCEFE3' 12 $true)); [void]$tx2.Children.Add((New-GreenText $src[1] '#7E9587' 10.5 $false))
        [void]$row.Children.Add($tx2)
        $isR = ($cst.Ready -contains $nm1); $isN = ($cst.NotOn -contains $nm1)
        $ok = New-GreenText $(if ($isR) { [string][char]0x2713 + ' ready' } elseif ($isN) { 'needs restart' } else { 'not installed' }) $(if ($isR) { $PerAppGreen.Hot } elseif ($isN) { '#FF9F43' } else { '#7E9587' }) 11 $true
        $ok.HorizontalAlignment = 'Right'; $ok.VerticalAlignment = 'Center'; [void]$row.Children.Add($ok)
        [void]$in.Children.Add($row)
    }
}
# ---- the green bits: Settings entry and the Channels page
$PerAppUI = @{}
$CableUrl = 'https://vb-audio.com/Cable/'
function New-GreenMark([double]$sz) {
    $gm = New-Object Windows.Shapes.Rectangle; $gm.Width = $sz; $gm.Height = $sz; $gm.Fill = Brush $PerAppGreen.Hot
    if ($markBmp) { $gm.OpacityMask = New-Mask $markBmp }
    $ge = New-Object Windows.Media.Effects.DropShadowEffect; $ge.ShadowDepth = 0; $ge.BlurRadius = 10; $ge.Color = Col $PerAppGreen.Hot; $ge.Opacity = 0.7; $gm.Effect = $ge
    return $gm
}
# a list of choices (speakers, cables, mics): one full-width row each, easy to hit, the chosen one lit with a check
function New-ChoiceStack([double]$top) { $cs = New-Object Windows.Controls.StackPanel; $cs.Margin = New-Object Windows.Thickness(0, $top, 0, 2); return $cs }
function New-Choice([string]$text, [string]$tag, [bool]$on) {
    $b = New-Object Windows.Controls.Border; $b.CornerRadius = New-Object Windows.CornerRadius(9); $b.MinHeight = 30; $b.Margin = New-Object Windows.Thickness(0, 0, 0, 3)
    $b.Padding = New-Object Windows.Thickness(10, 5, 10, 5); $b.Cursor = [Windows.Input.Cursors]::Hand; $b.Tag = $tag
    $b.BorderThickness = New-Object Windows.Thickness(1)
    $b.Background = Brush $(if ($on) { $PerAppGreen.Hot } else { '#12FFFFFF' }); $b.BorderBrush = Brush $(if ($on) { $PerAppGreen.Hot } else { '#1CFFFFFF' })
    $cg = New-Object Windows.Controls.Grid
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 11.5; $t.FontWeight = $(if ($on) { [Windows.FontWeights]::SemiBold } else { [Windows.FontWeights]::Normal })
    $t.Foreground = Brush $(if ($on) { '#06200F' } else { '#D6E6DC' }); $t.TextTrimming = 'CharacterEllipsis'; $t.VerticalAlignment = 'Center'; $t.Margin = New-Object Windows.Thickness(0, 0, 20, 0)
    [void]$cg.Children.Add($t)
    if ($on) { $ck = New-Object Windows.Controls.TextBlock; $ck.Text = [string][char]0xE73E; $ck.FontFamily = $window.FindResource('Icons'); $ck.FontSize = 11; $ck.Foreground = Brush '#06200F'; $ck.HorizontalAlignment = 'Right'; $ck.VerticalAlignment = 'Center'; [void]$cg.Children.Add($ck) }
    $b.Child = $cg; $b.ToolTip = $text
    $b.Add_MouseEnter({ param($src, $e) if ($src.Background.Color.A -ne 255) { $src.Background = Brush '#263DDC84'; $src.BorderBrush = Brush $PerAppGreen.Bd } })
    $b.Add_MouseLeave({ param($src, $e) if ($src.Background.Color.A -ne 255) { $src.Background = Brush '#12FFFFFF'; $src.BorderBrush = Brush '#1CFFFFFF' } })
    $b.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-PerApp ([string]$src.Tag) })
    return $b
}
function New-GreenChip([string]$text, [string]$tag, [bool]$on) {
    $gc = New-Object Windows.Controls.Border; $gc.CornerRadius = New-Object Windows.CornerRadius(11); $gc.Padding = New-Object Windows.Thickness(11, 5, 11, 5)
    $gc.Margin = New-Object Windows.Thickness(0, 0, 6, 6); $gc.Cursor = [Windows.Input.Cursors]::Hand; $gc.Tag = $tag
    $gc.BorderThickness = New-Object Windows.Thickness(1)
    $gc.Background = Brush $(if ($on) { $PerAppGreen.Hot } else { $PerAppGreen.Bg }); $gc.BorderBrush = Brush $(if ($on) { $PerAppGreen.Hot } else { $PerAppGreen.Bd })
    $gt = New-Object Windows.Controls.TextBlock; $gt.Text = $text; $gt.FontSize = 11.5; $gt.FontWeight = [Windows.FontWeights]::SemiBold
    $gt.Foreground = Brush $(if ($on) { '#06200F' } else { $PerAppGreen.Text }); $gc.Child = $gt
    $gc.Add_MouseEnter({ param($src, $e) if ($src.Background.Color -ne (Col $PerAppGreen.Hot)) { $src.BorderBrush = Brush $PerAppGreen.Hot } })
    $gc.Add_MouseLeave({ param($src, $e) if ($src.Background.Color -ne (Col $PerAppGreen.Hot)) { $src.BorderBrush = Brush $PerAppGreen.Bd } })
    $gc.Add_MouseLeftButtonDown({ param($src, $e) Do-PerApp ([string]$src.Tag); $e.Handled = $true })
    return $gc
}
function New-GreenText([string]$text, [string]$col, [double]$fs, [bool]$bold) {
    $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $text; $tb.Foreground = Brush $col; $tb.FontSize = $fs; $tb.TextWrapping = 'Wrap'
    if ($bold) { $tb.FontWeight = [Windows.FontWeights]::SemiBold }
    return $tb
}
function New-GreenSwitch([bool]$on, [string]$tag) {
    $sw = New-Object Windows.Controls.Border; $sw.Width = 44; $sw.Height = 24; $sw.CornerRadius = New-Object Windows.CornerRadius(12); $sw.HorizontalAlignment = 'Right'; $sw.VerticalAlignment = 'Center'; $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $tag
    $kn = New-Object Windows.Shapes.Ellipse; $kn.Width = 18; $kn.Height = 18; $kn.HorizontalAlignment = 'Left'; $kn.Margin = New-Object Windows.Thickness($(if ($on) { 23 } else { 3 }), 0, 0, 0); $sw.Child = $kn
    $sw.Background = Brush $(if ($on) { $PerAppGreen.Hot } else { '#2AFFFFFF' }); $kn.Fill = Brush $(if ($on) { '#06200F' } else { '#D9D7E2' })
    $sw.Add_MouseLeftButtonDown({ param($src, $e) Do-PerApp ([string]$src.Tag); $e.Handled = $true })
    return $sw
}
function New-GreenCard($into, [string]$title) {
    if ($title) {
        $hd = New-Object Windows.Controls.StackPanel; $hd.Orientation = 'Horizontal'; $hd.Margin = New-Object Windows.Thickness(4, 16, 0, 8); $hd.Tag = 'sechead'
        $gm = New-GreenMark 13; $gm.Margin = New-Object Windows.Thickness(0, 0, 7, 0); [void]$hd.Children.Add($gm)
        $ht = New-GreenText $title $PerAppGreen.Hot 10.5 $true; $ht.VerticalAlignment = 'Center'; [void]$hd.Children.Add($ht)
        [void]$into.Children.Add($hd)
    }
    $card = New-Object Windows.Controls.Border
    $card.CornerRadius = New-Object Windows.CornerRadius(14); $card.BorderThickness = New-Object Windows.Thickness(1); $card.Padding = New-Object Windows.Thickness(14, 10, 14, 12)
    $card.Background = New-Grad @(0, 0) @(1, 1) @(@((Col '#1C3DDC84'), 0), @((Col '#0A3DDC84'), 1)); $card.BorderBrush = Brush '#403DDC84'; $card.Tag = 'seccard'
    $in = New-Object Windows.Controls.StackPanel; $card.Child = $in
    [void]$into.Children.Add($card)
    return $in
}
function Add-GreenDivider($in) { $dv = New-Object Windows.Controls.Border; $dv.Height = 1; $dv.Background = Brush '#203DDC84'; $dv.Margin = New-Object Windows.Thickness(0, 10, 0, 8); [void]$in.Children.Add($dv) }
# Settings only keeps a short green entry that opens the Channels page
function Add-PerAppEntry {
    $in = New-GreenCard $UI.SetMore 'CHANNELS'
    $in.Parent.Cursor = [Windows.Input.Cursors]::Hand
    $gr = New-Object Windows.Controls.Grid
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(0, 0, 26, 0)
    [void]$sp.Children.Add((New-GreenText 'Game, Chat, Media, Aux and Mic channels' '#ECECF2' 13 $true))
    [void]$sp.Children.Add((New-GreenText $(if ($S.Channels) { 'On. Each channel has its own EQ and volume.' } else { 'Off. Tap to see what it does and turn it on.' }) '#8FA597' 11 $false))
    [void]$gr.Children.Add($sp)
    $ar = New-GreenText ([string][char]0xE76C) $PerAppGreen.Hot 12 $false; $ar.FontFamily = $window.FindResource('Icons'); $ar.HorizontalAlignment = 'Right'; $ar.VerticalAlignment = 'Center'
    [void]$gr.Children.Add($ar); [void]$in.Children.Add($gr)
    $in.Parent.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Show-View 'AppEq' })
}
$PerAppWhyOpen = $false
function Build-AppEq {
    $UI.AppEqList.Children.Clear(); $PerAppUI.Clear()
    # what it is, simply
    $intro = New-Object Windows.Controls.Border; $intro.CornerRadius = New-Object Windows.CornerRadius(14); $intro.Padding = New-Object Windows.Thickness(14, 12, 14, 12)
    $intro.BorderThickness = New-Object Windows.Thickness(1); $intro.BorderBrush = Brush '#553DDC84'
    $intro.Background = New-Grad @(0, 0) @(1, 1) @(@((Col '#2A3DDC84'), 0), @((Col '#0C3DDC84'), 1))
    $isp = New-Object Windows.Controls.StackPanel; $intro.Child = $isp
    [void]$isp.Children.Add((New-GreenText 'Every kind of sound gets its own EQ' '#F4F4F8' 14 $true))
    foreach ($cn in $ChanList) {
        $rw = New-Object Windows.Controls.Grid; $rw.Margin = New-Object Windows.Thickness(0, 7, 0, 0)
        $ic = New-GreenText $ChanInfo[$cn].Icon $PerAppGreen.Hot 12 $false; $ic.FontFamily = $window.FindResource('Icons'); $ic.Width = 20; $ic.HorizontalAlignment = 'Left'; $ic.Margin = New-Object Windows.Thickness(0, 2, 0, 0)
        $tt = New-GreenText ($ChanInfo[$cn].Label + '  ' + [char]0x00B7 + '  ' + $ChanInfo[$cn].Tip) '#CFE7D8' 11.5 $false; $tt.Margin = New-Object Windows.Thickness(24, 0, 0, 0)
        [void]$rw.Children.Add($ic); [void]$rw.Children.Add($tt); [void]$isp.Children.Add($rw)
    }
    $need = New-GreenText 'Each one has its own EQ, presets, volume and mute, and changing one never touches another. It needs free virtual audio cables (VB-CABLE): one per channel you want to use.' '#8FA597' 11 $false
    $need.Margin = New-Object Windows.Thickness(0, 10, 0, 0); [void]$isp.Children.Add($need)
    [void]$UI.AppEqList.Children.Add($intro)
    # master switch + why
    $in = New-GreenCard $UI.AppEqList ''
    $in.Parent.Margin = New-Object Windows.Thickness(0, 10, 0, 0)
    [void]$in.Children.Add((New-GreenText 'How do you want Unmusique to work?' '#ECECF2' 13 $true))
    $mode = New-ChoiceStack 8
    [void]$mode.Children.Add((New-Choice 'Channels: Game, Chat, Spotify, Browser and Mic each get their own EQ (uses free VB-Audio cables)' 'mode|on' ([bool]$S.Channels)))
    [void]$mode.Children.Add((New-Choice 'Keep it simple: one EQ for everything, like before. Nothing to download' 'mode|off' (-not $S.Channels)))
    [void]$in.Children.Add($mode)
    if ($S.Channels) {
        Add-GreenDivider $in
        $row = New-Object Windows.Controls.Grid; $row.MinHeight = 44
        $engTip = $(if (-not $S.EngineInDiscord) { 'Off: use streaming mode below while you share your screen' }
                    elseif ($EngOn) { 'On: your channels play as part of Discord, so a stream hears each app once, EQs and all, with nothing to switch' }
                    elseif ($EngFails -ge 3) { 'Couldn''t start inside Discord on this PC, so streaming mode below takes care of it' }
                    else { 'Starts once Discord is open: then a stream hears each app once, with nothing to switch' })
        [void]$row.Children.Add((New-SetLabel 'Keep Unmusique out of Discord streams' $engTip))
        [void]$row.Children.Add((New-GreenSwitch ([bool]$S.EngineInDiscord) 'engine'))
        [void]$in.Children.Add($row)
        if (-not $EngOn) {
            $row = New-Object Windows.Controls.Grid; $row.MinHeight = 44
            [void]$row.Children.Add((New-SetLabel 'Streaming on Discord' $(if ($S.StreamMode -and $S.StreamByAuto) { 'On because you''re live on Discord: everything plays straight to your speakers, so friends hear each sound once' } else { 'While on, everything plays straight to your speakers so friends hear each sound once (channel EQs rest, Master stays)' })))
            [void]$row.Children.Add((New-GreenSwitch ([bool]$S.StreamMode) 'streammode'))
            [void]$in.Children.Add($row)
            $row = New-Object Windows.Controls.Grid; $row.MinHeight = 44
            [void]$row.Children.Add((New-SetLabel 'Turn it on by itself' $(if ([int]$SessSync.Live -lt 0) { 'Can''t tell when you go live on this PC (your graphics card doesn''t report it), so use the switch above' } else { 'Switches on when you go live or share your screen on Discord, and off again after' })))
            [void]$row.Children.Add((New-GreenSwitch ([bool]$S.StreamAuto) 'streamauto'))
            [void]$in.Children.Add($row)
        }
        $selfAll = @()
        foreach ($cn0 in 'Game', 'Chat') { $cb0 = [string]$S[('Route' + $cn0)]; if ((Is-Direct $cn0) -and $cb0) { $selfAll += @(Read-Sessions -OnlyPlaying | Where-Object { ([string]$_).EndsWith('|' + $cb0) } | ForEach-Object { (Get-AppName (([string]$_).Split('|')[0])) + ' (set to ' + (Cable-NameFor $cn0) + ')' }) } }
        if ($selfAll.Count) {
            $wn = New-GreenText ('Doubled on stream: ' + (($selfAll | Select-Object -Unique) -join ', ') + '. In that app''s own audio settings, set its output to Default. Unmusique can''t change it from outside, and while it points at the cable your stream hears it twice.') '#FFB36B' 11 $true
            $wn.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$in.Children.Add($wn)
        }
    }
    $why = New-Object Windows.Controls.StackPanel; $why.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
    $wh = New-Object Windows.Controls.StackPanel; $wh.Orientation = 'Horizontal'; $wh.Cursor = [Windows.Input.Cursors]::Hand; $wh.Background = Brush '#01000000'
    $wa = New-GreenText $(if ($PerAppWhyOpen) { [string][char]0x25BE } else { [string][char]0x25B8 }) $PerAppGreen.Hot 12 $true; $wa.Margin = New-Object Windows.Thickness(0, 0, 6, 0)
    [void]$wh.Children.Add($wa); [void]$wh.Children.Add((New-GreenText 'Why is a download needed?' $PerAppGreen.Soft 12 $true))
    $wh.Add_MouseLeftButtonDown({ param($src, $e) $script:PerAppWhyOpen = -not $PerAppWhyOpen; Refresh-PerApp; $e.Handled = $true })
    [void]$why.Children.Add($wh)
    if ($PerAppWhyOpen) {
        $body = @(
            'Windows mixes every app''s sound into one stream before an EQ ever sees it, so on its own only one EQ can shape everything. That''s Master.',
            'A virtual audio cable is a free, tiny driver that looks like an extra pair of speakers. An app sent to it is kept apart from everything else.',
            'Unmusique picks each cable up, runs that channel''s EQ, volume and mute on it, and plays it to your real speakers, where Master shapes the final mix. This is how SteelSeries Sonar works too.',
            'Game, Chat and Spotify use the three cables that come with Voicemeeter; your Mic uses VB-CABLE. Both are free from VB-Audio, and Download all cables installs them for you.',
            'Channels add a few hundredths of a second of delay, which you won''t notice. Unmusique has to be running for routed channels to play.')
        foreach ($ln in $body) { $tb = New-GreenText ([string][char]0x2022 + '  ' + $ln) '#B9C9BF' 11 $false; $tb.Margin = New-Object Windows.Thickness(4, 6, 0, 0); [void]$why.Children.Add($tb) }
    }
    [void]$in.Children.Add($why)
    $bw = New-Object Windows.Controls.WrapPanel; $bw.Margin = New-Object Windows.Thickness(0, 10, 0, 0)
    [void]$bw.Children.Add((New-GreenChip 'App volume settings' 'appsound' $false))
    [void]$bw.Children.Add((New-GreenChip 'Refresh' 'refresh' $false))
    [void]$in.Children.Add($bw)
    if (-not $S.Channels) { return }
    if (-not (Load-Router)) { $er = New-GreenText ('The channel audio engine couldn''t start on this PC: ' + $RouteFail) '#FF8A8A' 11 $false; $er.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$in.Children.Add($er); return }
    $outs = @(Get-Outputs); $cables = @($outs | Where-Object { $_.Cable })
    # your speakers
    $in = New-GreenCard $UI.AppEqList 'YOUR SPEAKERS / HEADPHONES'
    [void]$in.Children.Add((New-GreenText 'Where every channel ends up (and where Master''s EQ runs).' '#8FA597' 10.5 $false))
    $ow = New-ChoiceStack 8
    $ph = Get-Physical -Fresh
    foreach ($o2 in $outs) { if (-not $o2.Cable) { [void]$ow.Children.Add((New-Choice (Short-Name $o2.Name) ('out|' + $o2.Id) ($o2.Id -eq $ph))) } }
    [void]$in.Children.Add($ow)
    # the channels and their cables
    $devs = @(Get-ChanDevices)
    Add-MoreCables $UI.AppEqList $cables $outs
    $in = New-GreenCard $UI.AppEqList 'CHANNELS'
    if (-not $devs.Count) { [void]$in.Children.Add((New-GreenText 'No cables found yet. Press Download all cables above.' $PerAppGreen.Soft 11.5 $false)); return }
    $first = $true
    foreach ($cn in $ChanRouted) {
        if (-not $first) { Add-GreenDivider $in }; $first = $false
        $hg = New-Object Windows.Controls.Grid
        $tl = New-Object Windows.Controls.StackPanel; $tl.Orientation = 'Horizontal'
        $ic = New-GreenText $ChanInfo[$cn].Icon $PerAppGreen.Hot 13 $false; $ic.FontFamily = $window.FindResource('Icons'); $ic.Margin = New-Object Windows.Thickness(0, 2, 8, 0)
        [void]$tl.Children.Add($ic); [void]$tl.Children.Add((New-GreenText $ChanInfo[$cn].Label '#ECECF2' 13 $true)); [void]$hg.Children.Add($tl)
        $st = New-GreenText '' $PerAppGreen.Soft 10.5 $true; $st.HorizontalAlignment = 'Right'; $st.VerticalAlignment = 'Center'; [void]$hg.Children.Add($st)
        $PerAppUI[$cn] = $st
        [void]$in.Children.Add($hg)
        $cur = [string]$S[('Route' + $cn)]
        if ($cn -in 'Game', 'Chat') {
            $dm = New-ChoiceStack 7
            [void]$dm.Children.Add((New-Choice $(if ($cn -eq 'Game') { 'Straight to your speakers: no delay, with its EQ, boost and bass while a game plays' } else { 'Straight to your speakers: no delay, nothing doubled on stream (volume only)' }) ('direct|' + $cn + '|1') ((Is-Direct $cn) -and -not ($S.ChanOff -and $S.ChanOff[$cn]))))
            [void]$dm.Children.Add((New-Choice 'Through Unmusique: its own EQ (adds a little delay)' ('direct|' + $cn + '|0') (-not (Is-Direct $cn) -and [bool]$cur)))
            if (Is-Direct $cn) { [void]$dm.Children.Add((New-Choice 'Off (this channel isn''t used)' ('direct|' + $cn + '|off') ([bool]($S.ChanOff -and $S.ChanOff[$cn])))) }
            [void]$in.Children.Add($dm)
            if (Is-Direct $cn) {
                [void]$in.Children.Add((New-GreenText $(if ($cn -eq 'Game') { 'Games play straight to your speakers, exactly in time (osu! included). While a game is playing, Game''s EQ, preamp and bass boost are added on top of Master, so they also shape anything else you hear during that time. The Game slider sets the game''s volume.' } else { 'Discord plays straight to your speakers, so screen sharing never sends your friends a copy. The Chat slider sets its volume. In Discord, keep Output Device on Default.' }) '#8FA597' 10.5 $false))
                continue
            }
        }
        $cw = New-ChoiceStack 7
        [void]$cw.Children.Add((New-Choice 'Off (this channel isn''t used)' ('cable|' + $cn + '|') (-not $cur)))
        $taken = @{}; foreach ($on in $ChanRouted) { if ($on -ne $cn -and $S[('Route' + $on)]) { $taken[[string]$S[('Route' + $on)]] = $on } }
        # Mic needs a real cable (Discord listens to its recording end); the others can use spare outputs too
        foreach ($cb in @(Get-Cables | Where-Object { Cable-Fits $cn $_ })) {
            $lbl = Short-Name $cb.Name; if ($cb.Spare) { $lbl += ' (spare, muted)' }; if ($taken.ContainsKey($cb.Id)) { $lbl += ' (' + $taken[$cb.Id] + ')' }
            [void]$cw.Children.Add((New-Choice $lbl ('cable|' + $cn + '|' + $cb.Id) ($cur -eq $cb.Id)))
        }
        [void]$in.Children.Add($cw)
        if ($cn -ne 'Mic' -and $cur) {
            [void]$in.Children.Add((New-GreenText 'Plays on:' '#8FA597' 10.5 $false))
            $pw = New-ChoiceStack 5
            $myOut = [string]$S[('Out' + $cn)]
            [void]$pw.Children.Add((New-Choice 'Your main speakers / headphones' ('chout|' + $cn + '|') (-not $myOut)))
            foreach ($o2 in $outs) { if (-not $o2.Cable -and $o2.Id -ne $ph) { [void]$pw.Children.Add((New-Choice (Short-Name $o2.Name) ('chout|' + $cn + '|' + $o2.Id) ($o2.Id -eq $myOut))) } }
            [void]$in.Children.Add($pw)
        }
        if ($cn -eq 'Mic' -and $cur) {
            [void]$in.Children.Add((New-GreenText 'Your microphone:' '#8FA597' 10.5 $false))
            $mw = New-ChoiceStack 5
            $mi = Get-MicIn
            $cabIn = @{}; foreach ($cr in $ChanRouted) { $ci0 = Find-CableInput ([string]$S[('Route' + $cr)]); if ($ci0) { $cabIn[$ci0] = $true } }
            # every recording device, Voicemeeter's outputs (B1, B2...) included; only the channel cables' own recording
            # ends are left out, since picking one would feed a channel back into itself
            foreach ($i2 in @(Get-Inputs -Fresh)) { if (-not $cabIn[$i2.Id]) { [void]$mw.Children.Add((New-Choice (Short-Name $i2.Name) ('mic|' + $i2.Id) ($i2.Id -eq $mi))) } }
            [void]$in.Children.Add($mw)
            $ex0 = $false; $on0 = $false; try { $on0 = [UmR]::IsOn('Mic'); $ex0 = [UmR]::IsExclusive('Mic') } catch {}
            if ($on0) {
            $mt = New-GreenText $(if ($ex0) { 'Private: your voice goes into its cable directly, so a screen share can''t record it a second time.' } else { 'Your cable doesn''t allow private use, so a screen share with sound may record your voice twice. In Windows sound settings, open this cable''s Properties > Advanced and tick "Allow applications to take exclusive control".' }) $(if ($ex0) { '#8FA597' } else { '#F2C46B' }) 10.5 $false
            $mt.Margin = New-Object Windows.Thickness(0, 6, 0, 0); [void]$in.Children.Add($mt)
            }
        }
        if ($cur) {
            $hint = $(switch ($cn) {
                'Game' { 'Games go here (Unmusique sorts them for you, or pick "Unmusique Game Cable" as the output in a game).' }
                'Chat' { 'Discord and other voice chat go here by themselves. If Discord stays on another channel: Discord > Settings > Voice & Video > Output Device > Default.' }
                'Media' { 'Spotify and music players go here.' }
                'Browser' { 'Browsers (YouTube, Twitch...) always play to Windows'' default, so while Browser is on, its cable is the default. Anything else left on default plays here too; your speakers still get it all.' }
                'Mic' { 'In Discord: Settings > Voice & Video > Input Device > Unmusique Mic Cable.' } })
            $ht2 = New-GreenText $hint '#7E9587' 10.5 $false; $ht2.Margin = New-Object Windows.Thickness(0, 2, 0, 0); [void]$in.Children.Add($ht2)
        }
    }
    # other apps -> Aux, and automatic sorting
    $in = New-GreenCard $UI.AppEqList 'SORTING APPS'
    $row = New-Object Windows.Controls.Grid; $row.MinHeight = 40
    [void]$row.Children.Add((New-SetLabel 'Sort new apps automatically' 'Games to Game, Discord to Chat, Spotify and music players to Spotify. Browsers and everything else play through Browser'))
    [void]$row.Children.Add((New-GreenSwitch ([bool]$S.AutoSort) 'autosort'))
    [void]$in.Children.Add($row)
    Add-GreenDivider $in
    [void]$in.Children.Add((New-GreenText 'Playing right now' '#ECECF2' 12.5 $true))
    $box = New-Object Windows.Controls.StackPanel; [void]$in.Children.Add($box)
    $PerAppUI.AppsBox = $box; $script:AppsSig = ''
    Fill-AppsBox
    Update-PerAppStatus
}
# the "Playing right now" list: rebuilt on its own every couple of seconds when something changes, without redrawing
# the whole page. A pick you just made shows straight away.
$AppPending = @{}; $AppsSig = ''
$AppSeen = @{}
function Fill-AppsBox {
    $box = $PerAppUI.AppsBox; if (-not $box) { return }
    # keep every app that played in the last few seconds, in a fixed (alphabetical) order, so rows don't jump around
    $now0 = [DateTime]::Now
    foreach ($it in @(Get-ChanSessions)) { $AppSeen[$it.Proc.ToLowerInvariant()] = @{ Proc = $it.Proc; Chan = [string]$it.Chan; Last = $now0 } }
    foreach ($k0 in @($AppSeen.Keys)) { if (($now0 - $AppSeen[$k0].Last).TotalSeconds -gt 10) { $AppSeen.Remove($k0) } }
    $apps = @($AppSeen.Values | ForEach-Object { @{ Proc = $_.Proc; Chan = $_.Chan; Name = (Get-AppName $_.Proc) } })
    foreach ($it in $apps) { $pk1 = $it.Proc.ToLowerInvariant(); if ($AppPending[$pk1]) { if ($now0 -lt $AppPending[$pk1].Until -and $it.Chan -ne $AppPending[$pk1].Chan) { $it.Chan = $AppPending[$pk1].Chan } else { $AppPending.Remove($pk1) } } }
    # same order as the channel list: Game, Chat, Spotify, Browser, then your speakers (by name inside each)
    $apps = @($apps | Sort-Object @{ Expression = { $ix = [Array]::IndexOf($ChanApp, [string]$_.Chan); if ($ix -lt 0) { 99 } else { $ix } } }, @{ Expression = { $_.Name } } | Select-Object -First 14)
    $opts = @(@($ChanApp | Where-Object { Chan-On $_ }) + @(''))
    $sig = (@($apps | ForEach-Object { $_.Proc + '=' + $_.Chan }) -join ';') + '|' + ($opts -join ',')
    if ($sig -eq $AppsSig -and $box.Children.Count) { return }
    $script:AppsSig = $sig
    $box.Children.Clear()
    if (-not $apps.Count) { $na = New-GreenText 'No apps are playing sound right now.' '#8FA597' 10.5 $false; $na.Margin = New-Object Windows.Thickness(0, 4, 0, 0); [void]$box.Children.Add($na); return }
    # one line per app: its icon and name, then one tap target per channel (icons, the chosen one lit and labelled)
    foreach ($it in $apps) {
        $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 6, 0, 0); $row.MinHeight = 34
        $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(1, 'Star'); $row.ColumnDefinitions.Add($c0)
        $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = [Windows.GridLength]::Auto; $row.ColumnDefinitions.Add($c1)
        $nm = New-Object Windows.Controls.DockPanel; $nm.VerticalAlignment = 'Center'; $nm.LastChildFill = $true; $nm.Margin = New-Object Windows.Thickness(0, 0, 6, 0)
        $ico = Get-AppIcon $it.Proc
        if ($ico) { $im = New-Object Windows.Controls.Image; $im.Source = $ico; $im.Width = 18; $im.Height = 18; $im.Margin = New-Object Windows.Thickness(0, 0, 7, 0); [Windows.Controls.DockPanel]::SetDock($im, 'Left'); [void]$nm.Children.Add($im) }
        $nt = New-GreenText $it.Name '#DCEFE3' 12 $true; $nt.TextWrapping = 'NoWrap'; $nt.TextTrimming = 'CharacterEllipsis'; $nt.VerticalAlignment = 'Center'; $nt.ToolTip = $it.Name
        [void]$nm.Children.Add($nt); [void]$row.Children.Add($nm)
        $seg = New-Object Windows.Controls.Border; $seg.CornerRadius = New-Object Windows.CornerRadius(10); $seg.Background = Brush '#14FFFFFF'; $seg.BorderBrush = Brush '#22FFFFFF'; $seg.BorderThickness = New-Object Windows.Thickness(1); $seg.Padding = New-Object Windows.Thickness(2)
        [Windows.Controls.Grid]::SetColumn($seg, 1)
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'; $seg.Child = $sp
        foreach ($cn in $opts) {
            $on = ([string]$it.Chan -eq [string]$cn)
            $b = New-Object Windows.Controls.Border; $b.CornerRadius = New-Object Windows.CornerRadius(8); $b.Height = 28; $b.MinWidth = 28; $b.Cursor = [Windows.Input.Cursors]::Hand
            $b.Background = Brush $(if ($on) { $PerAppGreen.Hot } else { '#00FFFFFF' }); $b.Tag = ('app|' + $it.Proc + '|' + $cn)
            $b.ToolTip = $(if ($cn) { $ChanInfo[$cn].Label } else { 'Speakers (just Master)' })
            $ic = New-Object Windows.Controls.TextBlock; $ic.FontFamily = $window.FindResource('Icons'); $ic.FontSize = 13; $ic.VerticalAlignment = 'Center'; $ic.HorizontalAlignment = 'Center'
            $ic.Text = $(if ($cn) { $ChanInfo[$cn].Icon } else { [string][char]0xE7F5 })
            $ic.Foreground = Brush $(if ($on) { '#06200F' } else { '#9FB8A8' })
            $b.Child = $ic
            $b.Add_MouseEnter({ param($src, $e) if ($src.Background.Color.A -eq 0) { $src.Background = Brush '#263DDC84' } })
            $b.Add_MouseLeave({ param($src, $e) if ($src.Background.Color.A -ne 255) { $src.Background = Brush '#00FFFFFF' } })
            $b.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-PerApp ([string]$src.Tag) })
            [void]$sp.Children.Add($b)
        }
        [void]$row.Children.Add($seg)
        [void]$box.Children.Add($row)
        # the channel it's on, spelled out under the name
        $where = New-GreenText $(if ($it.Chan) { 'on ' + $ChanInfo[[string]$it.Chan].Label } else { 'on your speakers' }) '#7E9587' 10 $false
        $where.Margin = New-Object Windows.Thickness($(if ($ico) { 25 } else { 0 }), -6, 0, 0)
        [void]$box.Children.Add($where)
    }
}
function Refresh-PerApp { if ($S.View -eq 'AppEq') { Build-AppEq } else { Build-SetMore }; try { Refresh-Channels } catch {}; try { Refresh-Big -Force } catch {} }
function Update-PerAppStatus {
    foreach ($cn in $ChanRouted) {
        $tb = $PerAppUI[$cn]; if (-not $tb) { continue }
        $rs = Get-RouteState $cn
        $tb.Text = $(switch ($rs) {
            'live' { [string][char]0x2713 + $(if ($cn -eq 'Mic') { ' processing your mic' } else { ' playing' }) }
            'waiting' { $(if ($cn -eq 'Mic') { 'starting' } else { 'ready, nothing playing' }) }
            'none' { 'off' }
            'cable is the default output' { 'pick your speakers above' }
            'spare silent' { 'this device goes silent when muted, so it can''t be a cable: pick another' }
            default { $rs } })
        $tb.Foreground = Brush $(if ($rs -eq 'live') { $PerAppGreen.Hot } elseif ($rs -in 'none', 'waiting') { '#77747F' } else { '#F2C46B' })
    }
}
function Do-PerApp([string]$act) {
    $pp = $act.Split('|')
    switch ($pp[0]) {
        'getall' { Start-CableInstall; return }
        'streammode' {
            $on0 = -not [bool]$S.StreamMode
            if (-not $on0 -and ([DateTime]::Now - $StreamLiveAt).TotalSeconds -lt 12) { $script:StreamHeld = $true }
            $S.StreamByAuto = $false; Set-StreamMode $on0; return }
        'streamauto' { $S.StreamAuto = -not [bool]$S.StreamAuto; Queue-Save; Refresh-PerApp; return }
        'engine' { $S.EngineInDiscord = -not [bool]$S.EngineInDiscord; $script:EngFails = 0; $script:EngTriedAt = [DateTime]::MinValue; Queue-Save; try { Update-Engine } catch {}; Refresh-PerApp; return }
        'direct' {
            $cn = $pp[1]; if (-not $S.Direct) { $S.Direct = @{} }; if (-not $S.ChanOff) { $S.ChanOff = @{} }
            if ($pp[2] -eq 'off') { $S.ChanOff[$cn] = $true; $S.Direct[$cn] = $true }
            else {
                $S.ChanOff.Remove($cn); $S.Direct[$cn] = ($pp[2] -eq '1')
                if (-not $S.Direct[$cn] -and -not [string]$S[('Route' + $cn)]) { [void](Auto-AssignCables) }
            }
            $DirectWarned.Remove($cn); $DirectSeen.Remove($cn); $DirectSince.Remove($cn)
            try { Update-Routes } catch {}
            # move the apps that belong to it to where the channel now lives
            foreach ($it in @(Get-ChanSessions)) {
                $k = $it.Proc.ToLowerInvariant()
                $w = $(if ($S.UserPicked -and $S.UserPicked.ContainsKey($k)) { [string]$S.UserPicked[$k] } else { Guess-Channel $it.Proc })
                if ($w -eq $cn) { [void](Assign-App $it.Proc $(if ($S.ChanOff[$cn]) { '' } else { $cn })) }
            }
            Queue-Save; Refresh-PerApp; return
        }
        'mode' {
            $wantOn = ($pp[1] -eq 'on')
            if ($wantOn -ne [bool]$S.Channels) { Do-PerApp 'toggle' }
            $S.ChannelsDeclined = (-not $wantOn); Queue-Save; try { Update-AppEqPill } catch {}
            return
        }
        'toggle' {
            $S.Channels = -not $S.Channels
            if ($S.Channels -and -not (Load-Router)) { Set-Note 'The channel audio engine couldn''t start on this PC' }
            # turning channels on without enough cables: offer to get them all, once
            if ($S.Channels -and -not $S.CableAsked -and @(Get-MissingCables).Count) {
                $S.CableAsked = $true; Queue-Save
                $haveN = 0; try { $haveN = @(Get-Outputs | Where-Object { $_.Cable }).Count } catch {}
                if ($haveN -lt 6) { Set-Note 'Not enough cables for every channel yet: press Download all cables' }
            }
            try { Update-Routes } catch {}
            try { Release-StrayApps } catch {}
            try { Apply-Eq } catch {}
            if (-not $S.Channels) { $S.RebootFor = ''; try { Check-RestartNeeded } catch {}; try { Restore-Default } catch {}; try { Fix-SimpleDefault } catch {} }
            $S.Active = ''; try { Update-ActiveEq } catch {}
            Queue-Save; Refresh-PerApp
        }
        'download' { Open-Url $CableUrl }
        'appsound' { try { Start-Process 'ms-settings:apps-volume' } catch {} }
        'refresh' { $DevCache.OutAt = [DateTime]::MinValue; $DevCache.InAt = [DateTime]::MinValue; $CableNameCache.At = [DateTime]::MinValue; $PhysCache.At = [DateTime]::MinValue; try { Update-Routes } catch {}; Refresh-PerApp }
        'cable' { if ($pp[2]) { $ManualPick[$pp[1]] = $true; $ManualPick[$pp[2]] = $true }; $S[('Route' + $pp[1])] = $pp[2]; if (-not $S.ChanOff) { $S.ChanOff = @{} }; if ($pp[2]) { $S.ChanOff.Remove($pp[1]) } else { $S.ChanOff[$pp[1]] = $true }; try { Update-Routes } catch {}; try { Release-StrayApps } catch {}; Queue-Save; Refresh-PerApp; if ($pp[2]) { $window.Dispatcher.BeginInvoke([Action]{ Auto-NameCables }, [Windows.Threading.DispatcherPriority]::Background) | Out-Null } }
        'out' { $S.OutId = $pp[1]; $PhysCache.At = [DateTime]::MinValue; try { Update-Routes } catch {}; try { Apply-Eq } catch {}; Queue-Save; Refresh-PerApp }
        'chout' { $S[('Out' + $pp[1])] = $pp[2]; try { Update-Routes } catch {}; Queue-Save; Refresh-PerApp }
        'mic' { $S.MicIn = $pp[1]; try { Update-Routes } catch {}; Queue-Save; Refresh-PerApp }
        'rename' { Rename-Channel $pp[1] }
        'autosort' { $S.AutoSort = -not $S.AutoSort; Queue-Save; Refresh-PerApp }
        'url' { Open-Url ($act.Substring(4)) }
        'app' {
            $key0 = $pp[1].ToLowerInvariant(); if (-not $S.UserPicked) { $S.UserPicked = @{} }; $S.UserPicked[$key0] = $pp[2]; Queue-Save
            $AppPending[$key0] = @{ Chan = $pp[2]; Until = [DateTime]::Now.AddSeconds(3) }
            Fill-AppsBox
            if (Assign-App $pp[1] $pp[2]) { $script:AppCheck = @{ Proc = $pp[1]; Want = $pp[2] }; $appCheckTimer.Stop(); $appCheckTimer.Start(); $SessSync.Kick = $true }
        }
    }
}
if ($S.Channels) { try { Update-Routes } catch {} }
try { Apply-Eq } catch {}   # Master pinned to your speakers
if (-not $S.Channels) { try { Fix-SimpleDefault } catch {} }

# ---- channel picker + volume / mute, shared by the EQ page and the full EQ's sidebar
# a slim volume bar with a live level meter behind it; drag or scroll to change
function New-ChanVolBar([string]$cn, [double]$h) {
    # a live meter only (how loud the channel is right now); volume is set elsewhere
    $bar = New-Object Windows.Controls.Grid; $bar.Height = [Math]::Max(14.0, $h + 10); $bar.Background = Brush '#01000000'; $bar.Tag = $cn; $bar.IsHitTestVisible = $false
    $trk = New-Object Windows.Controls.Border; $trk.Height = $h; $trk.CornerRadius = New-Object Windows.CornerRadius($h / 2); $trk.Background = Brush '#1CFFFFFF'; $trk.VerticalAlignment = 'Center'
    $mtr = New-Object Windows.Controls.Border; $mtr.Height = $h; $mtr.CornerRadius = New-Object Windows.CornerRadius($h / 2); $mtr.VerticalAlignment = 'Center'; $mtr.HorizontalAlignment = 'Left'; $mtr.Width = 0
    [void]$bar.Children.Add($trk); [void]$bar.Children.Add($mtr)
    [void]$ChanBars.Add(@{ Cn = $cn; Bar = $bar; Meter = $mtr; Hold = 0.0 })
    $bar.Add_SizeChanged({ param($src, $e) Draw-ChanBars })
    return $bar
}
$ChanBars = New-Object System.Collections.ArrayList
function Draw-ChanBars {
    $acc = Acc
    foreach ($cb in @($ChanBars)) {
        if (-not $cb.Bar.IsLoaded -and -not $cb.Bar.Parent) { continue }
        $pr = $S.Profiles[$cb.Cn]
        $cb.Meter.Background = Brush $(if ($pr.Mute) { '#55FFFFFF' } elseif ($cb.Cn -eq $S.Edit) { $acc } else { '#C9C6D4' })
        $cb.Meter.Opacity = $(if ($pr.Mute) { 0.5 } else { 1.0 })
    }
}
# live meters (how loud each channel is right now) while a channel view is showing
$chanMeter = New-Object Windows.Threading.DispatcherTimer
$chanMeter.Interval = [TimeSpan]::FromMilliseconds(70)
$chanMeter.Add_Tick({ try {
    if (-not $S.Expanded -or ($S.View -ne 'Eq' -and -not $BigEq)) { return }
    $appPk = $null
    foreach ($cb in @($ChanBars)) {
        if (-not $cb.Bar.Parent) { continue }
        $pk = 0.0
        if ($S.Profiles[$cb.Cn].Mute) { $pk = 0.0 }
        elseif ($cb.Cn -eq 'Master') { $pk = Out-Peak }
        elseif ($RouteOk -and $cb.Cn -ne 'Mic' -and (Is-Direct $cb.Cn)) {
            # channels that play straight to the speakers: the loudest of their own apps (read from each app itself)
            if ($null -eq $appPk) { $appPk = @{}; foreach ($ln in @([UmRoute]::AppPeaks())) { $pp = ([string]$ln).Split('|'); if ($pp.Count -eq 2) { $appPk[$pp[0]] = [double]::Parse($pp[1], [Globalization.CultureInfo]::InvariantCulture) } } }
            foreach ($ap in @($ChanAppsNow[$cb.Cn])) { $v = $appPk[[string]$ap]; if ($v -and [double]$v -gt $pk) { $pk = [double]$v } }
        }
        elseif ($RouteOk) { $pk = [double][UmR]::Peak($cb.Cn) }
        $tw = $cb.Bar.ActualWidth * [Math]::Min(1.0, [Math]::Sqrt($pk))
        $cb.Meter.Width = $cb.Meter.Width + ($tw - $cb.Meter.Width) * $(if ($tw -gt $cb.Meter.Width) { 0.7 } else { 0.18 })
    }
} catch {} })
$chanMeter.Start()
function New-MuteBtn([string]$cn, [double]$sz) {
    $mb = New-Object Windows.Controls.Button; $mb.Style = $window.FindResource('Round'); $mb.Width = $sz; $mb.Height = $sz; $mb.FontSize = [Math]::Round($sz * 0.42)
    $mb.Tag = $cn; $mb.Background = Brush '#00FFFFFF'
    $pr = $S.Profiles[$cn]
    $mb.Content = $(if ($pr.Mute) { [string][char]0xE74F } elseif ($cn -eq 'Mic') { [string][char]0xE720 } else { [string][char]0xE767 })
    $mb.Foreground = Brush $(if ($pr.Mute) { '#FF6B6B' } else { '#C9C6D4' })
    $mb.ToolTip = $(if ($pr.Mute) { 'Unmute ' + $ChanInfo[$cn].Label } else { 'Mute ' + $ChanInfo[$cn].Label })
    $mb.Add_Click({ param($src, $e) $cn2 = [string]$src.Tag; Set-ChanLevel $cn2 -1 (-not $S.Profiles[$cn2].Mute); Refresh-Channels })
    return $mb
}
# the EQ page (small card): six channel buttons, then the selected channel's volume and mute
# the channels to show: Master always, the others only while they're on and have their cable
function Shown-Channels {
    if (-not $S.Channels) { return @('Master', 'Media', 'Browser') }
    return @($ChanList | Where-Object { $_ -eq 'Master' -or (Chan-On $_) })
}
function Build-EqTargets {
    $UI.EqTargets.Children.Clear()
    $shown = @(Shown-Channels)
    if ($shown -notcontains [string]$S.Edit) { try { Set-Target 'Master' } catch { $S.Edit = 'Master' } }
    $UI.EqTargets.Columns = $shown.Count
    $UI.EqTargets.Visibility = $(if ($shown.Count -gt 1) { 'Visible' } else { 'Collapsed' })
    foreach ($tn in $shown) {
        $tb = New-Object Windows.Controls.Button; $tb.Style = $window.FindResource('Chip'); $tb.Tag = $tn
        $tb.Margin = New-Object Windows.Thickness(1, 0, 1, 0); $tb.HorizontalContentAlignment = 'Center'; $tb.Height = 30; $tb.Padding = New-Object Windows.Thickness(0)
        $tb.Content = New-ChanIcon $tn 17 $window
        $pr = $S.Profiles[$tn]
        if ($S.Edit -eq $tn) { $tb.Background = $window.FindResource('Chrome'); $tb.Foreground = Brush '#0C0B10' }
        else { $tb.Background = Brush '#00FFFFFF'; $tb.Foreground = Brush $(if ($pr.Mute) { '#FF6B6B' } elseif (-not $pr.On) { '#6E6B78' } else { '#C9C6D4' }) }
        $tb.ToolTip = $ChanInfo[$tn].Label + '  ' + [char]0x00B7 + '  ' + $(if (@($ChanAppsNow[$tn]).Count) { 'Playing: ' + ((@($ChanAppsNow[$tn]) | ForEach-Object { Get-AppName $_ }) -join ', ') } else { $ChanInfo[$tn].Tip })
        $tb.ToolTip = $tb.ToolTip + "`nRight-click to reset this channel"
        $tb.Add_Click({ param($src, $e) Set-Target ([string]$src.Tag) })
        $tb.Add_MouseRightButtonUp({ param($src, $e)
            $cn3 = [string]$src.Tag
            $r = [System.Windows.MessageBox]::Show(('Reset the ' + (Profile-Label $cn3) + ' channel (EQ, preset, boost, volume and mute)? Other channels stay as they are.'), 'Unmusique', 'YesNo', 'Question')
            if ($r -eq 'Yes') { Reset-Channel $cn3 }
            $e.Handled = $true })
        [void]$UI.EqTargets.Children.Add($tb)
    }
    # the selected channel's volume row
    $UI.EqChanRow.Children.Clear()
    foreach ($cb in @($ChanBars)) { if ($cb.Bar.Parent -eq $UI.EqChanRow) { $ChanBars.Remove($cb) } }
    $cn = [string]$S.Edit
    $UI.EqChanRow.ColumnDefinitions.Clear()
    foreach ($cw0 in 'Auto', 'Auto', '*') { $cdf = New-Object Windows.Controls.ColumnDefinition; $cdf.Width = $(if ($cw0 -eq '*') { New-Object Windows.GridLength(1, 'Star') } else { [Windows.GridLength]::Auto }); $UI.EqChanRow.ColumnDefinitions.Add($cdf) }
    $nm = New-Object Windows.Controls.TextBlock; $nm.Text = $ChanInfo[$cn].Label; $nm.Foreground = Brush '#F4F4F8'; $nm.FontSize = 12.5; $nm.FontWeight = [Windows.FontWeights]::Bold
    $nm.VerticalAlignment = 'Center'; $nm.MinWidth = 48; $nm.MaxWidth = 84; $nm.TextTrimming = 'CharacterEllipsis'; $nm.Margin = New-Object Windows.Thickness(0, 0, 4, 0)
    [Windows.Controls.Grid]::SetColumn($nm, 0); [void]$UI.EqChanRow.Children.Add($nm)
    $mb = New-MuteBtn $cn 26; [Windows.Controls.Grid]::SetColumn($mb, 1); $mb.Margin = New-Object Windows.Thickness(0, 0, 8, 0); [void]$UI.EqChanRow.Children.Add($mb)
    $vb = New-ChanVolBar $cn 5; [Windows.Controls.Grid]::SetColumn($vb, 2); [void]$UI.EqChanRow.Children.Add($vb)
    $UI.EqChanRow.ToolTip = 'How loud ' + $ChanInfo[$cn].Label + ' is right now'
    Draw-ChanBars
}
function Refresh-Channels { try { Build-EqTargets } catch {}; try { if ($BigEq) { Build-BigTargets } } catch {}; try { Update-EqStatus } catch {} }
# the full EQ: a Sonar-style sidebar with every channel, its volume, meter, mute and on/off
function Build-BigTargets {
    if (-not $BigEq -or -not $BU.BChanList) { return }
    $BU.BChanList.Children.Clear()
    foreach ($cb in @($ChanBars)) { if ($cb.Bar.Tag -and $cb.Big) { $ChanBars.Remove($cb) } }
    $acc = Acc
    foreach ($tn in @(Shown-Channels)) {
        $pr = $S.Profiles[$tn]; $sel = ($S.Edit -eq $tn)
        $row = New-Object Windows.Controls.Border; $row.CornerRadius = New-Object Windows.CornerRadius(12); $row.Padding = New-Object Windows.Thickness(9, 6, 6, 5); $row.Margin = New-Object Windows.Thickness(0, 0, 0, 4)
        $row.BorderThickness = New-Object Windows.Thickness(1); $row.Cursor = [Windows.Input.Cursors]::Hand; $row.Tag = $tn
        $row.Background = Brush $(if ($sel) { Acc '30' } else { '#08FFFFFF' }); $row.BorderBrush = Brush $(if ($sel) { Acc 'AA' } else { '#0EFFFFFF' })
        if ($sel) { $gl = New-Object Windows.Media.Effects.DropShadowEffect; $gl.ShadowDepth = 0; $gl.BlurRadius = 14; $gl.Color = Col $acc; $gl.Opacity = 0.45; $row.Effect = $gl }
        $sp = New-Object Windows.Controls.StackPanel; $row.Child = $sp
        $top = New-Object Windows.Controls.Grid
        $ic = New-ChanIcon $tn 15 $BigEq; $ic.HorizontalAlignment = 'Left'; $ic.VerticalAlignment = 'Center'
        if ($ic -is [Windows.Controls.TextBlock]) { $ic.Foreground = Brush $(if ($sel) { $acc } elseif ($pr.Mute) { '#FF6B6B' } else { '#C9C6D4' }) }
        $nm = New-Object Windows.Controls.TextBlock; $nm.Text = $ChanInfo[$tn].Label; $nm.FontSize = 12.5; $nm.FontWeight = [Windows.FontWeights]::Bold; $nm.VerticalAlignment = 'Center'; $nm.Margin = New-Object Windows.Thickness(22, 0, 0, 0)
        $nm.Foreground = Brush $(if ($sel) { '#FFFFFF' } else { '#D9D7E2' })
        # a dot: green = sound coming through, grey = set up but quiet / EQ off, amber = not set up
        $rs = 'live'; try { $rs = Get-RouteState $tn } catch {}
        $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 6; $dot.Height = 6; $dot.VerticalAlignment = 'Center'; $dot.HorizontalAlignment = 'Left'
        $dot.Margin = New-Object Windows.Thickness((26 + 7.2 * $ChanInfo[$tn].Label.Length), 1, 0, 0)
        $dot.Fill = Brush $(if (-not $pr.On) { '#55FFFFFF' } elseif ($rs -eq 'live') { '#3DDC84' } elseif ($rs -in 'waiting') { '#77747F' } else { '#F2C46B' })
        $dot.ToolTip = $(if (-not $pr.On) { 'EQ off for this channel' } elseif ($rs -eq 'live') { 'Sound is coming through' } elseif ($rs -eq 'waiting') { 'Ready, nothing playing' } elseif ($rs -eq 'off') { 'Channel audio is off (green Channels page)' } elseif ($rs -eq 'none') { 'No cable picked for this channel yet' } else { $rs })
        $mb = New-MuteBtn $tn 22; $mb.HorizontalAlignment = 'Right'
        [void]$top.Children.Add($ic); [void]$top.Children.Add($nm); [void]$top.Children.Add($dot); [void]$top.Children.Add($mb)
        [void]$sp.Children.Add($top)
        $apps0 = @($ChanAppsNow[$tn])
        if ($apps0.Count) {
            $an = New-Object Windows.Controls.TextBlock; $an.FontSize = 10.5; $an.Foreground = Brush '#9A97A6'; $an.TextTrimming = 'CharacterEllipsis'; $an.Margin = New-Object Windows.Thickness(22, 0, 4, 0)
            $an.Text = (Get-AppName $apps0[0]) + $(if ($apps0.Count -gt 1) { ' +' + ($apps0.Count - 1) } else { '' })
            $an.ToolTip = ($apps0 | ForEach-Object { Get-AppName $_ }) -join ', '
            [void]$sp.Children.Add($an)
        }
        $vb = New-ChanVolBar $tn 4; $vb.Margin = New-Object Windows.Thickness(0, 1, 3, 0)
        $ChanBars[$ChanBars.Count - 1].Big = $true
        [void]$sp.Children.Add($vb)
        $row.Add_MouseLeftButtonDown({ param($src, $e) if (-not $e.Handled) { Set-Target ([string]$src.Tag); $e.Handled = $true } })
        [void]$BU.BChanList.Children.Add($row)
    }
    $su = New-Object Windows.Controls.TextBlock; $su.Text = 'Set up channels  ' + [char]0x203A; $su.FontSize = 11; $su.FontWeight = [Windows.FontWeights]::SemiBold
    $su.Foreground = Brush '#3DDC84'; $su.Cursor = [Windows.Input.Cursors]::Hand; $su.Margin = New-Object Windows.Thickness(6, 4, 0, 0)
    $su.ToolTip = 'Cables, your speakers, which app goes where'
    $su.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Show-View 'AppEq' })
    [void]$BU.BChanList.Children.Add($su)
    Draw-ChanBars
}
# which apps are in each channel right now (from the cables they play into)
$ChanAppsNow = @{}
function Update-ChanApps {
    $now = @{}
    if ($S.Channels -and $RouteOk) {
        foreach ($it in @(Get-ChanSessions)) {
            $cn = $it.Chan
            if (-not $cn) { continue }
            if (-not $now[$cn]) { $now[$cn] = @() }; $now[$cn] += $it.Proc
        }
    }
    $sig0 = (($ChanAppsNow.Keys | Sort-Object | ForEach-Object { $_ + '=' + ($ChanAppsNow[$_] -join ',') }) -join ';')
    $sig1 = (($now.Keys | Sort-Object | ForEach-Object { $_ + '=' + ($now[$_] -join ',') }) -join ';')
    $script:ChanAppsNow = $now
    return ($sig0 -ne $sig1)
}
# an app's own icon (from its .exe) and its proper name, remembered per app
$AppIconCache = @{}; $AppNameCache = @{}
function Get-AppIcon([string]$proc) {
    $key = $proc.ToLowerInvariant()
    if ($AppIconCache.ContainsKey($key)) { return $AppIconCache[$key] }
    $bmp = $null
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        $path = [string](Get-Process -Name $proc -ErrorAction SilentlyContinue | Where-Object { $_.Path } | Select-Object -First 1).Path
        if ($path) {
            $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($path)
            if ($ico) {
                $bmp = [Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($ico.Handle, [Windows.Int32Rect]::Empty, [Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
                $bmp.Freeze(); $ico.Dispose()
            }
        }
    } catch {}
    $AppIconCache[$key] = $bmp
    return $bmp
}
function Get-AppName([string]$proc) {
    $key = $proc.ToLowerInvariant()
    if ($AppNameCache.ContainsKey($key)) { return $AppNameCache[$key] }
    $nm0 = $proc
    try {
        $pr2 = Get-Process -Name $proc -ErrorAction SilentlyContinue | Where-Object { $_.Path } | Select-Object -First 1
        if ($pr2) {
            $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($pr2.Path)
            $dsc = $(if ($vi.ProductName -and $vi.ProductName.Length -le 24) { $vi.ProductName } elseif ($vi.FileDescription -and $vi.FileDescription.Length -le 24) { $vi.FileDescription } else { '' })
            if ($dsc -and $dsc -notmatch '(?i)microsoft.*windows|operating system') { $nm0 = $dsc.Trim() }
        }
    } catch {}
    $AppNameCache[$key] = $nm0
    return $nm0
}
# a channel's picture: the app that's playing in it, or the channel's own symbol when nothing is
function New-ChanIcon([string]$cn, [double]$sz, $res) {
    $apps2 = @($ChanAppsNow[$cn])
    $img0 = $null; if ($apps2.Count) { $img0 = Get-AppIcon $apps2[0] }
    if (-not $img0) {
        $gl = New-Object Windows.Controls.TextBlock; $gl.Text = $ChanInfo[$cn].Icon; $gl.FontFamily = $res.FindResource('Icons'); $gl.FontSize = [Math]::Round($sz * 0.78); $gl.HorizontalAlignment = 'Center'; $gl.VerticalAlignment = 'Center'
        return $gl
    }
    $hg = New-Object Windows.Controls.Grid; $hg.Width = $sz + 6; $hg.Height = $sz + 2
    $im = New-Object Windows.Controls.Image; $im.Source = $img0; $im.Width = $sz; $im.Height = $sz; $im.HorizontalAlignment = 'Center'; $im.VerticalAlignment = 'Center'
    [Windows.Media.RenderOptions]::SetBitmapScalingMode($im, 'HighQuality')
    [void]$hg.Children.Add($im)
    if ($apps2.Count -gt 1) {
        # more than one app: a small count, so it never looks like only that one app is in there
        $bd = New-Object Windows.Controls.Border; $bd.CornerRadius = New-Object Windows.CornerRadius(5); $bd.Background = Brush '#E6141217'; $bd.Padding = New-Object Windows.Thickness(2, 0, 2, 0)
        $bd.HorizontalAlignment = 'Right'; $bd.VerticalAlignment = 'Bottom'; $bd.Margin = New-Object Windows.Thickness(0, 0, -3, -3)
        $bt = New-Object Windows.Controls.TextBlock; $bt.Text = '+' + ($apps2.Count - 1); $bt.FontSize = 8; $bt.FontWeight = [Windows.FontWeights]::Bold; $bt.Foreground = Brush '#FFFFFF'
        $bd.Child = $bt; [void]$hg.Children.Add($bd)
    }
    return $hg
}
$chanAppsTimer = New-Object Windows.Threading.DispatcherTimer
$chanAppsTimer.Interval = [TimeSpan]::FromSeconds(1.5)
$chanAppsTimer.Add_Tick({ try {
    try { Update-GameLive } catch {}
    try { Update-MeterDevice } catch {}
    try { Update-Engine } catch {}
    try { Update-StreamAuto } catch {}
    try { Log-AudioDiag } catch {}
    if (-not $VmFreed -and $RouteOk) { $script:VmFreed = $true; Free-Voicemeeter }
    if (-not $S.Channels) { if ($ChanAppsNow.Count) { $script:ChanAppsNow = @{}; Refresh-Channels }; return }
    if (-not $S.Expanded -and -not $BigEq) { return }
    if (Update-ChanApps) { Refresh-Channels }
    if ($S.View -eq 'AppEq' -and $PerAppUI.AppsBox) { Fill-AppsBox }
} catch {} })
$chanAppsTimer.Start()
# reset just this channel (EQ, preset, boost, volume, mute)
function Reset-Channel([string]$cn) {
    $S.Profiles[$cn] = New-ChanProfile
    if ($S.Edit -eq $cn) {
        $S.Bass = $false; $S.Preset = 'Flat'; $S.Preamp = 0.0; $S.Enabled = $true
        Tween-To @(0, 0, 0, 0, 0, 0, 0, 0, 0, 0); Update-Preamp; Update-EqSwitch; Build-Chips
    }
    Apply-Eq; Queue-Save; Refresh-Channels
}

# ------------------------------------------------------------------ your profile (used by Community and the welcome screen)
# Kept on this PC in your settings. "Publish profile" shares it with the Community, where your presets show your
# picture and name and people can open your page. Your public picture is your GitHub one (or a picture link you give),
# because the Community is stored on GitHub.
$ProfColours = @('#8F6BFF', '#4DA3FF', '#2EE6D6', '#5BE37D', '#FFE14D', '#FF9F43', '#FF3B6B', '#E36BFF', '#F4F4F8')
function Get-Prof { if (-not $S.Prof) { $S.Prof = @{} }; return $S.Prof }
function Prof-Name { $pf = Get-Prof; if ($pf.Display) { return [string]$pf.Display }; if ($pf.User) { return [string]$pf.User }; return [Environment]::UserName }
function Prof-Colour { $pf = Get-Prof; if ([string]$pf.Color -match '^#[0-9A-Fa-f]{6}$') { return [string]$pf.Color }; return '#8F6BFF' }
$AvatarCache = @{}
# a picture from this PC (loaded without locking the file) or from the web (downloads in the background)
function Get-AvatarImage([string]$src) {
    if (-not $src) { return $null }
    if ($AvatarCache.ContainsKey($src)) { return $AvatarCache[$src] }
    $bi = $null
    try {
        $bi = New-Object Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        if ($src -match '^https://') { $bi.UriSource = New-Object Uri $src; $bi.CreateOptions = 'IgnoreColorProfile' }
        elseif (Test-Path -LiteralPath $src) { $bi.UriSource = New-Object Uri $src; $bi.CacheOption = 'OnLoad'; $bi.CreateOptions = 'IgnoreImageCache' }
        else { return $null }
        $bi.DecodePixelWidth = 160
        $bi.EndInit()
        if (-not $bi.IsDownloading) { $bi.Freeze() }
    } catch { $bi = $null }
    $AvatarCache[$src] = $bi
    return $bi
}
# a round picture; while it loads (or with no picture) it shows the first letter on the person's colour
function New-Avatar([string]$src, [double]$sz, [string]$name, [string]$col) {
    $avg = New-Object Windows.Controls.Grid; $avg.Width = $sz; $avg.Height = $sz
    $bg = New-Object Windows.Shapes.Ellipse; $bg.Fill = New-Grad @(0, 0) @(1, 1) @(@((Col $col), 0), @((Mix-Col (Col $col) 0.45 20 18 30), 1))
    $lt = New-Object Windows.Controls.TextBlock; $lt.Text = $(if ($name) { $name.Substring(0, 1).ToUpperInvariant() } else { '?' })
    $lt.FontSize = [Math]::Round($sz * 0.44); $lt.FontWeight = [Windows.FontWeights]::Bold; $lt.Foreground = Brush '#FFFFFF'; $lt.HorizontalAlignment = 'Center'; $lt.VerticalAlignment = 'Center'
    [void]$avg.Children.Add($bg); [void]$avg.Children.Add($lt)
    $img = Get-AvatarImage $src
    if ($img) {
        $pic = New-Object Windows.Shapes.Ellipse
        $ib = New-Object Windows.Media.ImageBrush $img; $ib.Stretch = 'UniformToFill'; $pic.Fill = $ib
        if ($img.IsDownloading) { $pic.Opacity = 0; $img.Add_DownloadCompleted({ try { $pic.Opacity = 1 } catch {} }.GetNewClosure()) }
        [void]$avg.Children.Add($pic)
    }
    $ring = New-Object Windows.Shapes.Ellipse; $ring.Stroke = Brush '#40FFFFFF'; $ring.StrokeThickness = 1; [void]$avg.Children.Add($ring)
    return $avg
}
function Get-MyAvatar { $pf = Get-Prof; if ($pf.Avatar -and (Test-Path -LiteralPath ([string]$pf.Avatar))) { return [string]$pf.Avatar }; return '' }
# a published person: their picture link, else their GitHub picture
function Get-PubAvatar($pr) { if ($pr -and [string]$pr.Avatar -match '^community/avatars/[0-9a-f]+\.jpg$') { return 'https://raw.githubusercontent.com/xarp-unmusique/unmusique/main/' + $pr.Avatar }; if ($pr -and [string]$pr.Avatar -match '^https://') { return [string]$pr.Avatar }; if ($pr -and $pr.Owner) { return '' }; if ($pr -and $pr.Github) { return 'https://avatars.githubusercontent.com/' + [Uri]::EscapeDataString([string]$pr.Github) + '?s=96' }; return '' }
function Pick-Avatar {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Pick a profile picture'; $dlg.Filter = 'Pictures|*.png;*.jpg;*.jpeg;*.gif;*.bmp;*.webp'
    if (-not $dlg.ShowDialog()) { return }
    try {
        $ext = [IO.Path]::GetExtension($dlg.FileName).ToLowerInvariant()
        $dst = Join-Path $DataDir ('avatar-' + [DateTime]::Now.ToString('yyyyMMddHHmmss') + $ext)
        Copy-Item -LiteralPath $dlg.FileName -Destination $dst -Force
        $old = [string](Get-Prof).Avatar
        (Get-Prof).Avatar = $dst
        if ($old -and $old -ne $dst -and $old.StartsWith($DataDir)) { Remove-Item -LiteralPath $old -ErrorAction SilentlyContinue }
        Queue-Save
    } catch { Set-Note 'That picture couldn''t be used' }
}
# Settings: who you are, at a glance
function Add-ProfileEntry {
    $sec = New-SetSection 'PROFILE'
    $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 8, 0, 8); $row.Cursor = [Windows.Input.Cursors]::Hand; $row.Background = Brush '#01000000'
    $av = New-Avatar (Get-MyAvatar) 44 (Prof-Name) (Prof-Colour); $av.HorizontalAlignment = 'Left'; [void]$row.Children.Add($av)
    $ptx = New-Object Windows.Controls.StackPanel; $ptx.Margin = New-Object Windows.Thickness(56, 0, 24, 0); $ptx.VerticalAlignment = 'Center'
    $n1 = New-Object Windows.Controls.TextBlock; $n1.Text = Prof-Name; $n1.Foreground = Brush '#F4F4F8'; $n1.FontSize = 14; $n1.FontWeight = [Windows.FontWeights]::Bold; $n1.TextTrimming = 'CharacterEllipsis'
    $n2 = New-Object Windows.Controls.TextBlock; $n2.Foreground = Brush '#8D8A98'; $n2.FontSize = 11; $n2.TextTrimming = 'CharacterEllipsis'
    $pf = Get-Prof; $n2.Text = $(if ($pf.User) { '@' + $pf.User + '  ' + [char]0x00B7 + '  ' } else { '' }) + 'Picture, name, bio and your presets'
    [void]$ptx.Children.Add($n1); [void]$ptx.Children.Add($n2); [void]$row.Children.Add($ptx)
    $ar = New-Object Windows.Controls.TextBlock; $ar.Text = [string][char]0xE76C; $ar.FontFamily = $window.FindResource('Icons'); $ar.FontSize = 11; $ar.Foreground = Brush '#8D8A98'; $ar.HorizontalAlignment = 'Right'; $ar.VerticalAlignment = 'Center'
    [void]$row.Children.Add($ar)
    $row.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; $Comm.Mode = 'me'; $Comm.Direct = $true; Go-Community })
    [void]$sec.Children.Add($row)
}

# ------------------------------------------------------------------ welcome screen (replaces the opening animation)
# A short, personal hello when Unmusique starts: your picture, a message you write, the time, in a look you choose.
# Click it to skip. Settings > Welcome screen.
# a different hello each time: some go by the time of day, most are just friendly. Never the same one twice running.
$Greetings = @('Hey', 'Hi there', 'Hello', 'Welcome back', 'Good to see you', 'Look who''s back', 'Hey hey', 'What''s up', 'Howdy', 'Yo',
    'Ready to vibe', 'Let''s get loud', 'Press play', 'Back for more', 'Ahoy', 'Hola', 'Bonjour', 'Ciao', 'Hallo', 'Konnichiwa', 'Salut', 'Oi', 'Aloha', 'Hey you')
$WelcomeGreet = ''
# these ask something, so the message ends with "?" ("What's up, xarp?")
$QuestionGreets = @('What''s up', 'Ready to vibe', 'Back for more', 'Up late')
function Get-Greeting {
    if ($WelcomeGreet) { return $WelcomeGreet }
    $hr = [DateTime]::Now.Hour
    $timed = $(if ($hr -lt 5) { @('Good night', 'Up late', 'Night owl mode') } elseif ($hr -lt 12) { @('Good morning', 'Morning', 'Rise and shine') } elseif ($hr -lt 18) { @('Good afternoon', 'Afternoon') } else { @('Good evening', 'Evening') })
    if (-not $S.WelcomeRandom) { return $timed[0] }
    $pool = @($Greetings + $timed + $timed) | Where-Object { $_ -ne [string]$S.LastGreet }
    $gr0 = $pool[(Get-Random -Maximum $pool.Count)]
    $S.LastGreet = $gr0; Queue-Save
    return $gr0
}
function Expand-WelcomeText([string]$t) {
    $pf = Get-Prof
    $gr1 = $(if ($t -match '\{greeting\}') { Get-Greeting } else { '' })
    $out = ($t -replace '\{name\}', (Prof-Name) -replace '\{user\}', $(if ($pf.User) { '@' + $pf.User } else { Prof-Name }) -replace '\{greeting\}', $gr1 -replace '\{day\}', [DateTime]::Now.ToString('dddd'))
    if ($gr1 -and $QuestionGreets -contains $gr1) { $out = $out.TrimEnd(); if ($out -notmatch '[.!?]$') { $out += '?' } }
    return $out
}
$WelcomeWin = $null
$WelcomeParts = @{}
function Scale-Keys($st, $frames) { Keys $st ([Windows.Media.ScaleTransform]::ScaleXProperty) $frames; Keys $st ([Windows.Media.ScaleTransform]::ScaleYProperty) $frames }
function Show-Welcome([switch]$Preview) {
    try { if ($WelcomeWin) { $WelcomeWin.Close() } } catch {}
    $script:WelcomeGreet = ''; $script:WelcomeGreet = Get-Greeting
    $lay = [string]$S.WelcomeLayout; $bgk = [string]$S.WelcomeBg
    $acc = $(switch ($bgk) { 'profile' { Prof-Colour } 'dark' { '#2A2833' } default { Acc } })
    $big = ($lay -eq 'center'); $mini = ($lay -eq 'minimal')
    $ac = Col $acc
    $hot = Mix-Col $ac 0.35 255 255 255
    $ww = New-Object Windows.Window
    $ww.WindowStyle = 'None'; $ww.AllowsTransparency = $true; $ww.Background = [Windows.Media.Brushes]::Transparent; $ww.Topmost = $true; $ww.ShowInTaskbar = $false
    $ww.ResizeMode = 'NoResize'; $ww.SizeToContent = 'WidthAndHeight'; $ww.ShowActivated = $false
    $ww.FontFamily = $window.FontFamily
    $rad = $(if ($mini) { 30 } else { 24 })
    # the card, and a sheen that sweeps across it once it's open
    $host0 = New-Object Windows.Controls.Grid; $host0.Margin = New-Object Windows.Thickness(34)
    $root = New-Object Windows.Controls.Border; $root.CornerRadius = New-Object Windows.CornerRadius($rad)
    $root.Padding = $(if ($mini) { New-Object Windows.Thickness(10, 10, 24, 10) } elseif ($big) { New-Object Windows.Thickness(48, 38, 48, 34) } else { New-Object Windows.Thickness(24, 20, 30, 20) })
    $root.Background = $(switch ($bgk) {
        'glass' { New-Grad @(0, 0) @(1, 1) @(@(([Windows.Media.Color]::FromArgb(205, 24, 22, 30)), 0), @(([Windows.Media.Color]::FromArgb(185, 14, 13, 18)), 1)) }
        'dark' { New-Grad @(0, 0) @(1, 1) @(@((Col '#F21A1820'), 0), @((Col '#F20E0D12'), 1)) }
        default { New-Grad @(0, 0) @(1, 1) @(@((With-Alpha (Mix-Col $ac 0.55 22 20 28) 245), 0), @((With-Alpha (Mix-Col $ac 0.2 10 9 14) 245), 1)) } })
    $root.BorderBrush = New-Object Windows.Media.SolidColorBrush (With-Alpha $hot 110); $root.BorderThickness = New-Object Windows.Thickness(1)
    $sh = New-Object Windows.Media.Effects.DropShadowEffect; $sh.BlurRadius = 34; $sh.ShadowDepth = 8; $sh.Opacity = 0.55; $sh.Color = (With-Alpha (Mix-Col $ac 0.3 0 0 0) 255); $root.Effect = $sh
    $sheen = New-Object Windows.Controls.Border; $sheen.CornerRadius = $root.CornerRadius; $sheen.IsHitTestVisible = $false
    $sg = New-Object Windows.Media.LinearGradientBrush; $sg.StartPoint = New-Object Windows.Point(0, 0.2); $sg.EndPoint = New-Object Windows.Point(1, 0.8)
    foreach ($gs in @(@(0, 0), @(0.42, 0), @(0.5, 46), @(0.58, 0), @(1, 0))) { $sg.GradientStops.Add((New-Object Windows.Media.GradientStop ([Windows.Media.Color]::FromArgb([byte]$gs[1], 255, 255, 255)), $gs[0])) }
    $sgt = New-Object Windows.Media.TranslateTransform -1.2, 0; $sg.RelativeTransform = $sgt; $sheen.Background = $sg
    [void]$host0.Children.Add($root); [void]$host0.Children.Add($sheen)
    # the whole thing unfolds from a thin bar
    $wst = New-Object Windows.Media.ScaleTransform 0.2, 0.5; $wtt = New-Object Windows.Media.TranslateTransform 0, 14
    $wtg = New-Object Windows.Media.TransformGroup; $wtg.Children.Add($wst); $wtg.Children.Add($wtt)
    $host0.RenderTransform = $wtg; $host0.RenderTransformOrigin = New-Object Windows.Point($(if ($big) { 0.5 } else { 0.12 }), 0.5); $host0.Opacity = 0
    $pan = New-Object Windows.Controls.StackPanel; $pan.Orientation = $(if ($big) { 'Vertical' } else { 'Horizontal' })
    $blur = New-Object Windows.Media.Effects.BlurEffect; $blur.Radius = 14; $pan.Effect = $blur
    $avSz = $(if ($big) { 96 } elseif ($mini) { 40 } else { 64 })
    $avBox = $null; $ring = $null; $ast = $null; $art = $null
    if ($S.WelcomeAvatar) {
        $avBox = New-Object Windows.Controls.Grid
        $halo = New-Object Windows.Shapes.Ellipse; $halo.Width = $avSz + 18; $halo.Height = $avSz + 18; $halo.Fill = New-Object Windows.Media.SolidColorBrush (With-Alpha $ac 90)
        $hfx = New-Object Windows.Media.Effects.BlurEffect; $hfx.Radius = 16; $halo.Effect = $hfx
        $hst = New-Object Windows.Media.ScaleTransform 1, 1; $halo.RenderTransform = $hst; $halo.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
        $av = New-Avatar (Get-MyAvatar) $avSz (Prof-Name) $(if ($bgk -eq 'profile') { '#FFFFFF' } else { Prof-Colour })
        # a ring that draws itself around the picture
        $rd = $avSz + 9; $th = $(if ($mini) { 2 } else { 2.5 })
        $ring = New-Object Windows.Shapes.Ellipse; $ring.Width = $rd; $ring.Height = $rd; $ring.StrokeThickness = $th
        $ring.Stroke = New-Grad @(0, 0) @(1, 1) @(@(([Windows.Media.Colors]::White), 0), @($hot, 1))
        $circ = [Math]::PI * ($rd - $th) / $th
        $ring.StrokeDashArray = New-Object Windows.Media.DoubleCollection; $ring.StrokeDashArray.Add($circ); $ring.StrokeDashArray.Add($circ + 1)
        $ring.StrokeDashOffset = $circ; $ring.StrokeDashCap = 'Round'
        $ring.RenderTransform = New-Object Windows.Media.RotateTransform -90; $ring.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
        [void]$avBox.Children.Add($halo); [void]$avBox.Children.Add($av); [void]$avBox.Children.Add($ring)
        $avBox.HorizontalAlignment = 'Center'; $avBox.VerticalAlignment = 'Center'
        $avBox.Margin = $(if ($big) { New-Object Windows.Thickness(0, 0, 0, 18) } else { New-Object Windows.Thickness(0, 0, $(if ($mini) { 12 } else { 20 }), 0) })
        $ast = New-Object Windows.Media.ScaleTransform 0.3, 0.3; $art = New-Object Windows.Media.RotateTransform -30
        $atg = New-Object Windows.Media.TransformGroup; $atg.Children.Add($ast); $atg.Children.Add($art)
        $avBox.RenderTransform = $atg; $avBox.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $avBox.Opacity = 0
        [void]$pan.Children.Add($avBox)
    }
    $txt = New-Object Windows.Controls.StackPanel; $txt.VerticalAlignment = 'Center'; $txt.HorizontalAlignment = $(if ($big) { 'Center' } else { 'Left' })
    # the greeting, word by word
    $fs1 = $(if ($big) { 32 } elseif ($mini) { 15 } else { 22 })
    $wp = New-Object Windows.Controls.WrapPanel; $wp.HorizontalAlignment = $txt.HorizontalAlignment; $wp.MaxWidth = $(if ($big) { 520 } else { 420 })
    $words = @(([string](Expand-WelcomeText ([string]$S.WelcomeMsg))).Split(' ') | Where-Object { $_ })
    $wordEls = @()
    foreach ($wd in $words) {
        $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $wd + ' '; $tb.Foreground = Brush '#FFFFFF'; $tb.FontSize = $fs1; $tb.FontWeight = [Windows.FontWeights]::Bold
        $tb.Opacity = 0; $tb.RenderTransform = New-Object Windows.Media.TranslateTransform 0, ($fs1 * 0.6)
        [void]$wp.Children.Add($tb); $wordEls += $tb
    }
    [void]$txt.Children.Add($wp)
    # an accent line that grows under it
    $bar = New-Object Windows.Controls.Border; $bar.Height = $(if ($mini) { 2 } else { 3 }); $bar.CornerRadius = New-Object Windows.CornerRadius(2); $bar.Width = $(if ($big) { 120 } elseif ($mini) { 40 } else { 64 })
    $bar.HorizontalAlignment = $txt.HorizontalAlignment; $bar.Margin = New-Object Windows.Thickness(0, $(if ($mini) { 3 } else { 6 }), 0, 0)
    $bar.Background = New-Grad @(0, 0) @(1, 0) @(@(([Windows.Media.Colors]::White), 0), @((With-Alpha $hot 0), 1))
    $bst = New-Object Windows.Media.ScaleTransform 0, 1; $bar.RenderTransform = $bst; $bar.RenderTransformOrigin = New-Object Windows.Point($(if ($big) { 0.5 } else { 0 }), 0.5)
    [void]$txt.Children.Add($bar)
    $lines = @()
    if ($S.WelcomeSub -and -not $mini) {
        $t2 = New-Object Windows.Controls.TextBlock; $t2.Text = Expand-WelcomeText ([string]$S.WelcomeSub); $t2.Foreground = New-Object Windows.Media.SolidColorBrush (With-Alpha (Mix-Col $ac 0.25 255 255 255) 235)
        $t2.FontSize = $(if ($big) { 15 } else { 13 }); $t2.Margin = New-Object Windows.Thickness(0, 8, 0, 0); $t2.TextAlignment = $(if ($big) { 'Center' } else { 'Left' }); $t2.TextWrapping = 'Wrap'; $t2.MaxWidth = 380
        $lines += $t2
    }
    if ($S.WelcomeClock -and -not $mini) {
        $t3 = New-Object Windows.Controls.TextBlock; $t3.Text = [DateTime]::Now.ToString('h:mm tt') + '  ' + [char]0x00B7 + '  ' + [DateTime]::Now.ToString('dddd, MMMM d')
        $t3.Foreground = Brush '#B0FFFFFF'; $t3.FontSize = 12; $t3.FontWeight = [Windows.FontWeights]::SemiBold; $t3.Margin = New-Object Windows.Thickness(0, 10, 0, 0); $t3.TextAlignment = $(if ($big) { 'Center' } else { 'Left' })
        $lines += $t3
    }
    foreach ($ln in $lines) { $ln.Opacity = 0; $ln.RenderTransform = New-Object Windows.Media.TranslateTransform 0, 10; [void]$txt.Children.Add($ln) }
    [void]$pan.Children.Add($txt)
    $root.Child = $pan; $ww.Content = $host0
    $ww.Add_MouseLeftButtonDown({ try { $welcomeOut.Interval = [TimeSpan]::FromMilliseconds(10); $welcomeOut.Stop(); $welcomeOut.Start() } catch {} })
    $script:WelcomeWin = $ww
    $script:WelcomeParts = @{ Host = $host0; Scale = $wst; Move = $wtt; Blur = $blur; Words = $wordEls; Lines = $lines; Av = $avBox; Big = $big }
    $ww.Show()
    $ww.UpdateLayout()
    $wa = Get-WidgetArea
    if ($big) { $ww.Left = $wa.Left + ($wa.Width - $ww.ActualWidth) / 2; $ww.Top = $wa.Top + ($wa.Height - $ww.ActualHeight) / 2 - 30 }
    else {
        $ww.Left = [Math]::Max($wa.Left, [Math]::Min($window.Left + 10, $wa.Right - $ww.ActualWidth))
        $ww.Top = $(if ($window.Top - $ww.ActualHeight + 34 -gt $wa.Top) { $window.Top - $ww.ActualHeight + 34 } else { $window.Top + 90 })
    }
    # in: the card unfolds from a bar and comes into focus...
    Keys $host0 $OP @(@(0, 0), @(240, 1, 'Soft'))
    Keys $wst ([Windows.Media.ScaleTransform]::ScaleXProperty) @(@(0, 0.2), @(80, 0.2, 'Linear'), @(640, 1, 'Back'))
    Keys $wst ([Windows.Media.ScaleTransform]::ScaleYProperty) @(@(0, 0.5), @(420, 1, 'Out'))
    Keys $wtt $TY @(@(0, 14), @(560, 0, 'Out'))
    Keys $blur ([Windows.Media.Effects.BlurEffect]::RadiusProperty) @(@(0, 14), @(160, 14, 'Linear'), @(560, 0, 'Out'))
    $welcomeUnblur.Tag = $pan; $welcomeUnblur.Start()
    # ...the picture spins in and its ring draws round it...
    if ($avBox) {
        Keys $avBox $OP @(@(0, 0), @(200, 0, 'Linear'), @(460, 1, 'Soft'))
        Scale-Keys $ast @(@(0, 0.3), @(200, 0.3, 'Linear'), @(760, 1, 'Back'))
        Keys $art ([Windows.Media.RotateTransform]::AngleProperty) @(@(0, -30), @(200, -30, 'Linear'), @(780, 0, 'Out'))
        Keys $ring ([Windows.Shapes.Shape]::StrokeDashOffsetProperty) @(@(0, $circ), @(380, $circ, 'Linear'), @(1180, 0, 'InOut'))
        Keys $ring.RenderTransform ([Windows.Media.RotateTransform]::AngleProperty) @(@(0, -90), @(380, -90, 'Linear'), @(1180, 270, 'InOut'))
        Scale-Keys $hst @(@(0, 1), @(900, 1, 'Linear'), @(1300, 1.18, 'Soft'), @(1900, 1, 'Soft'))
    }
    # ...the greeting rises in word by word, the line grows under it, then the rest
    $i = 0
    foreach ($tb in $wordEls) {
        $d0 = 330 + 75 * $i
        Keys $tb $OP @(@(0, 0), @($d0, 0, 'Linear'), @(($d0 + 340), 1, 'Soft'))
        Keys $tb.RenderTransform $TY @(@(0, ($fs1 * 0.6)), @($d0, ($fs1 * 0.6), 'Linear'), @(($d0 + 520), 0, 'Back'))
        $i++
    }
    $after = 330 + 75 * $wordEls.Count
    Keys $bst ([Windows.Media.ScaleTransform]::ScaleXProperty) @(@(0, 0), @($after, 0, 'Linear'), @(($after + 520), 1, 'Out'))
    $li = 0
    foreach ($ln in $lines) {
        $d0 = $after + 120 + 120 * $li
        Keys $ln $OP @(@(0, 0), @($d0, 0, 'Linear'), @(($d0 + 380), 1, 'Soft')); Keys $ln.RenderTransform $TY @(@(0, 10), @($d0, 10, 'Linear'), @(($d0 + 460), 0, 'Out'))
        $li++
    }
    # a sheen sweeps across once it's all there
    Keys $sgt $TX @(@(0, -1.2), @(($after + 150), -1.2, 'Linear'), @(($after + 1050), 1.2, 'InOut'))
    $welcomeOut.Interval = [TimeSpan]::FromSeconds([Math]::Max(1.0, [double]$S.WelcomeSecs) + 0.6)
    $welcomeOut.Tag = $(if ($Preview) { 'preview' } else { '' })
    $welcomeOut.Start()
}
$welcomeOut = New-Object Windows.Threading.DispatcherTimer
$welcomeOut.Add_Tick({ $welcomeOut.Stop(); try {
    $wp0 = $WelcomeParts; if (-not $WelcomeWin -or -not $wp0.Host) { return }
    # out: the words drift up and away, then the card folds back to a bar and blurs out
    $i = 0
    foreach ($tb in @($wp0.Words)) { $d0 = 30 * $i; Keys $tb $OP @(@(0, $tb.Opacity), @($d0, $tb.Opacity, 'Linear'), @(($d0 + 220), 0, 'Soft')); Keys $tb.RenderTransform $TY @(@(0, 0), @($d0, 0, 'Linear'), @(($d0 + 260), -10, 'In')); $i++ }
    foreach ($ln in @($wp0.Lines)) { Keys $ln $OP @(@(0, $ln.Opacity), @(200, 0, 'Soft')) }
    try { $welcomeUnblur.Stop(); $wp0.Host.Children[0].Child.Effect = $wp0.Blur } catch {}
    Keys $wp0.Blur ([Windows.Media.Effects.BlurEffect]::RadiusProperty) @(@(0, 0), @(140, 0, 'Linear'), @(440, 12, 'In'))
    Keys $wp0.Scale ([Windows.Media.ScaleTransform]::ScaleXProperty) @(@(0, 1), @(160, 1, 'Linear'), @(480, 0.25, 'In'))
    Keys $wp0.Scale ([Windows.Media.ScaleTransform]::ScaleYProperty) @(@(0, 1), @(260, 1, 'Linear'), @(480, 0.55, 'In'))
    Keys $wp0.Move $TY @(@(0, 0), @(480, -10, 'In'))
    Keys $wp0.Host $OP @(@(0, 1), @(260, 1, 'Linear'), @(480, 0, 'Soft'))
    $welcomeClose.Start()
} catch {} })
$welcomeUnblur = New-Object Windows.Threading.DispatcherTimer
$welcomeUnblur.Interval = [TimeSpan]::FromMilliseconds(650)
$welcomeUnblur.Add_Tick({ $welcomeUnblur.Stop(); try { if ($welcomeUnblur.Tag) { $welcomeUnblur.Tag.Effect = $null } } catch {} })
$welcomeClose = New-Object Windows.Threading.DispatcherTimer
$welcomeClose.Interval = [TimeSpan]::FromMilliseconds(520)
$welcomeClose.Add_Tick({ $welcomeClose.Stop(); try { if ($WelcomeWin) { $WelcomeWin.Close(); $script:WelcomeWin = $null } } catch {}; Reveal-Widget })
$WelcomeHolding = $false
function Reveal-Widget {
    if (-not $WelcomeHolding) { return }
    $script:WelcomeHolding = $false; $welcomeSafety.Stop()
    $UI.WinGrid.IsHitTestVisible = $true
    Keys $UI.WinGrid $OP @(@(0, 0), @(420, 1, 'Soft'))
}
# never stuck hidden: if the welcome goes wrong, the widget shows anyway
$welcomeSafety = New-Object Windows.Threading.DispatcherTimer
$welcomeSafety.Interval = [TimeSpan]::FromSeconds(9)
$welcomeSafety.Add_Tick({ $welcomeSafety.Stop(); Reveal-Widget })
# Settings > Welcome screen
function New-SetTextRow($panel, [string]$title, [string]$desc, [string]$key, [int]$max) {
    Add-SetDivider $panel
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(0, 9, 0, 9)
    $lb = New-SetLabel $title $desc; $lb.Margin = New-Object Windows.Thickness(0); [void]$sp.Children.Add($lb)
    $bd = New-Object Windows.Controls.Border; $bd.CornerRadius = New-Object Windows.CornerRadius(10); $bd.Background = Brush '#14FFFFFF'; $bd.BorderBrush = Brush '#16FFFFFF'; $bd.BorderThickness = New-Object Windows.Thickness(1); $bd.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
    $tb = New-Object Windows.Controls.TextBox; $tb.Text = [string]$S[$key]; $tb.MaxLength = $max; $tb.Background = [Windows.Media.Brushes]::Transparent; $tb.BorderThickness = New-Object Windows.Thickness(0)
    $tb.Foreground = Brush '#ECECF2'; $tb.CaretBrush = Brush '#FFFFFF'; $tb.FontSize = 12.5; $tb.Padding = New-Object Windows.Thickness(9, 6, 9, 6); $tb.Tag = $key
    $tb.Add_TextChanged({ param($src, $e) $S[[string]$src.Tag] = $src.Text; Queue-Save })
    $bd.Child = $tb; [void]$sp.Children.Add($bd)
    [void]$panel.Children.Add($sp)
}
function Add-WelcomeSettings {
    $sec = New-SetSection 'WELCOME SCREEN'
    Add-SetToggle $sec 'Intro' 'Welcome screen' 'A personal hello when Unmusique starts (click it to skip)'
    New-SetTextRow $sec 'Message' 'Use {greeting}, {name}, {user} or {day}' 'WelcomeMsg' 60
    Add-SetToggle $sec 'WelcomeRandom' 'Random greetings' 'A different {greeting} each time: Hey, Welcome back, Bonjour, Good morning...'
    New-SetTextRow $sec 'Second line' 'Anything you like, or leave it empty' 'WelcomeSub' 90
    Add-SetChoice $sec 'WelcomeLayout' 'Layout' 'A card above the widget, big in the middle of the screen, or a small pill' @(@('card', 'Card'), @('center', 'Centre'), @('minimal', 'Pill')) ([string]$S.WelcomeLayout)
    Add-SetChoice $sec 'WelcomeBg' 'Background' 'Your accent colour, your profile colour, dark, or see-through glass' @(@('accent', 'Accent'), @('profile', 'Profile colour'), @('dark', 'Dark'), @('glass', 'Glass')) ([string]$S.WelcomeBg)
    Add-SetToggle $sec 'WelcomeAvatar' 'Show my picture' 'Your profile picture next to the message'
    Add-SetToggle $sec 'WelcomeClock' 'Show the time and date' 'Under the message'
    Add-SetChoice $sec 'WelcomeSecs' 'How long' 'How long it stays before it fades' @(@('1.8', 'Short'), @('2.8', 'Normal'), @('4.5', 'Long')) ($(@('1.8', '2.8', '4.5') | Sort-Object { [Math]::Abs([double]::Parse($_, $inv) - [double]$S.WelcomeSecs) } | Select-Object -First 1))
    Add-SetButtons $sec @(,@('welcomepreview', 'Preview'))
}

# ---- publishing straight from the app: no account, no browser
# Every Unmusique has its own private key (kept in your settings folder, locked to your Windows account). What you
# publish is signed with it, so your profile and presets are provably yours: nobody else can change them or take
# your username. Posts go to the Community inbox, and the Community picks them up within a few minutes.
$CommTopic = 'unmusique-community-df5613571f70'
$IdPath = Join-Path $DataDir 'identity.key'
$MyId = $null
function Get-Identity {
    if ($MyId) { return $MyId }
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 2048
    $xml = $null
    try { Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue } catch {}
    if (Test-Path -LiteralPath $IdPath) {
        try { $xml = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($IdPath), $null, 'CurrentUser')) } catch { $xml = $null }
    }
    if ($xml) { $rsa.FromXmlString($xml) }
    else {
        $rsa.PersistKeyInCsp = $false
        $bytes = [Text.Encoding]::UTF8.GetBytes($rsa.ToXmlString($true))
        try { [IO.File]::WriteAllBytes($IdPath, [Security.Cryptography.ProtectedData]::Protect($bytes, $null, 'CurrentUser')) } catch { Write-Log 'community' ('could not save identity: ' + $_.Exception.Message) }
    }
    $pub = $rsa.ExportParameters($false)
    $sha = [Security.Cryptography.SHA256]::Create()
    $owner = ([BitConverter]::ToString($sha.ComputeHash($pub.Modulus)) -replace '-', '').Substring(0, 16).ToLowerInvariant()
    $script:MyId = @{ Rsa = $rsa; Owner = $owner; N = [Convert]::ToBase64String($pub.Modulus); E = [Convert]::ToBase64String($pub.Exponent) }
    return $MyId
}
# a picture, made small (128 px JPEG) for sending
function Get-AvatarB64([string]$path) {
    try {
        $bi = New-Object Windows.Media.Imaging.BitmapImage
        $bi.BeginInit(); $bi.UriSource = New-Object Uri $path; $bi.CacheOption = 'OnLoad'; $bi.CreateOptions = 'IgnoreImageCache'; $bi.DecodePixelWidth = 160; $bi.EndInit()
        $enc = New-Object Windows.Media.Imaging.JpegBitmapEncoder; $enc.QualityLevel = 86
        $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bi))
        $ms = New-Object IO.MemoryStream; $enc.Save($ms)
        return [Convert]::ToBase64String($ms.ToArray())
    } catch { return '' }
}
$PubSync = [hashtable]::Synchronized(@{ Done = $true; Ok = $false; Error = ''; What = '' })
function Publish-Comm([string]$kind, $data) {
    if (-not $PubSync.Done) { Set-Note 'Still sending the last one...'; return }
    $id = Get-Identity
    $data['kind'] = $kind
    $data['time'] = [int][Math]::Floor(([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds)
    $json = $data | ConvertTo-Json -Compress -Depth 4
    $sig = $id.Rsa.SignData([Text.Encoding]::UTF8.GetBytes($json), 'SHA256')
    $env = [ordered]@{ v = 1; data = $json; n = $id.N; e = $id.E; sig = [Convert]::ToBase64String($sig) } | ConvertTo-Json -Compress
    $PubSync.Done = $false; $PubSync.Ok = $false; $PubSync.Error = ''; $PubSync.What = $kind
    $pps = [powershell]::Create()
    [void]$pps.AddScript({
        param($sync, $topic, $body)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8; $wc.Headers['User-Agent'] = 'Unmusique'
            if ($body.Length -gt 3800) { $wc.Headers['X-Filename'] = 'unmusique.json' }
            [void]$wc.UploadString('https://ntfy.sh/' + $topic, 'PUT', $body)
            $sync.Ok = $true
        } catch { $sync.Error = $_.Exception.Message }
        $sync.Done = $true
    }).AddArgument($PubSync).AddArgument($CommTopic).AddArgument($env)
    [void]$pps.BeginInvoke()
    $pubTimer.Start()
    Set-Note 'Publishing...'
}
$pubTimer = New-Object Windows.Threading.DispatcherTimer
$pubTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$pubTimer.Add_Tick({
    if (-not $PubSync.Done) { return }
    $pubTimer.Stop()
    if ($PubSync.Ok) {
        Set-Note $(if ($PubSync.What -eq 'profile') { 'Profile published! It shows up in Community within a few minutes.' } else { 'Preset published! It shows up in Community within a few minutes.' })
        if ($PubSync.What -eq 'profile') { (Get-Prof).Published = (Get-Date).ToString('yyyy-MM-dd'); Queue-Save }
    } else { Set-Note 'Couldn''t publish right now. Check your internet and try again.'; Write-Log 'community' ('publish failed: ' + $PubSync.Error) }
    try { if ($S.View -eq 'Community') { Build-Community } } catch {}
})

# ------------------------------------------------------------------ community presets
# Presets other listeners published. They live in community/presets.json in the Unmusique repo; "Publish" opens a
# ready-made GitHub post, and the repo adds it to the list by itself within a minute or two.
$CommGold = '#FFC65C'; $CommHot = '#FF7A59'
$Comm = @{ Items = @(); Profiles = @{}; Mode = 'list'; Who = ''; Direct = $false; Loaded = $false; Busy = $false; Error = ''; Query = ''; Sort = 'new'; PubOpen = $false; From = 'Eq'; At = [DateTime]::MinValue }
$CommSync = [hashtable]::Synchronized(@{ Done = $false; Json = ''; Prof = ''; Error = '' })
function New-CommBrush { return (New-Grad @(0, 0) @(1, 1) @(@((Col $CommGold), 0), @((Col $CommHot), 1))) }
# the eye-catching gold button used everywhere community presets are offered
function Set-CommLook($btn) {
    $btn.Background = New-CommBrush; $btn.Foreground = Brush '#1A0E05'; $btn.BorderBrush = Brush '#00FFFFFF'; $btn.FontWeight = [Windows.FontWeights]::Bold
    $ge = New-Object Windows.Media.Effects.DropShadowEffect; $ge.ShadowDepth = 0; $ge.BlurRadius = 12; $ge.Color = Col $CommGold; $ge.Opacity = 0.55; $btn.Effect = $ge
    $gp = New-Object Windows.Media.Animation.DoubleAnimation
    $gp.From = 0.25; $gp.To = 0.7; $gp.AutoReverse = $true; $gp.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $gp.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(1400)); $gp.EasingFunction = New-Ease 'Soft'
    $ge.BeginAnimation([Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $gp)
}
function Go-Community {
    $script:Comm.From = $(if ($S.View -and $S.View -ne 'Community') { [string]$S.View } else { 'Eq' })
    if ($BigEq) { try { Close-BigPresets } catch {} }
    if (-not $S.Expanded) { try { Expand } catch {} }
    Show-View 'Community'
}
$UI.AppEqBackBtn.Add_Click({ Show-View $(if ($AppEqFrom -and $AppEqFrom -ne 'AppEq') { $AppEqFrom } else { 'Eq' }) })
$AppEqFrom = 'Eq'
$UI.CommBackBtn.Add_Click({
    # inside Community (a profile, or editing yours) the arrow goes back to the list first
    if ($Comm.Mode -ne 'list' -and -not $Comm.Direct) { $Comm.Mode = 'list'; $UI.CommScroll.ScrollToTop(); Build-Community; return }
    $Comm.Mode = 'list'; $Comm.Direct = $false
    Show-View $(if ($Comm.From -and $Comm.From -ne 'Community') { $Comm.From } else { 'Eq' }) })
function Open-Community {
    $UI.CommScroll.ScrollToTop()
    Build-Community
    if (-not $Comm.Busy -and (([DateTime]::Now - $Comm.At).TotalSeconds -gt 45 -or -not $Comm.Loaded)) { Fetch-Community }
}
function Fetch-Community {
    $Comm.Busy = $true; $Comm.Error = ''; $CommSync.Done = $false; $CommSync.Json = ''; $CommSync.Prof = ''; $CommSync.Error = ''
    $cps = [powershell]::Create()
    [void]$cps.AddScript({
        param($sync)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8
            $wc.Headers['User-Agent'] = 'Unmusique-community'
            $base = 'https://raw.githubusercontent.com/xarp-unmusique/unmusique/main'
            try {
                # the newest commit, so a just-published preset isn't hidden by GitHub's few-minute cache
                $wc.Headers['Accept'] = 'application/vnd.github.sha'
                $sha = $wc.DownloadString('https://api.github.com/repos/xarp-unmusique/unmusique/commits/main').Trim()
                if ($sha -match '^[0-9a-f]{40}$') { $base = 'https://raw.githubusercontent.com/xarp-unmusique/unmusique/' + $sha }
            } catch {}
            $wc.Headers.Remove('Accept')
            $sync.Json = $wc.DownloadString($base + '/community/presets.json?t=' + [DateTime]::UtcNow.Ticks)
            try { $sync.Prof = $wc.DownloadString($base + '/community/profiles.json?t=' + [DateTime]::UtcNow.Ticks) } catch { $sync.Prof = '' }
        } catch { $sync.Error = $_.Exception.Message }
        $sync.Done = $true
    }).AddArgument($CommSync)
    [void]$cps.BeginInvoke()
    $commTimer.Start()
    Build-Community
}
$commTimer = New-Object Windows.Threading.DispatcherTimer
$commTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$commTimer.Add_Tick({
    if (-not $CommSync.Done) { return }
    $commTimer.Stop(); $Comm.Busy = $false; $Comm.At = [DateTime]::Now
    if ($CommSync.Error) { $Comm.Error = 'Couldn''t reach the community list. Check your connection and try again.' }
    else {
        try {
            $list = @()
            foreach ($cp in @($CommSync.Json | ConvertFrom-Json)) {
                $gg = @($cp.gains | ForEach-Object { [Math]::Max(-12.0, [Math]::Min(12.0, [double]$_)) })
                if ($gg.Count -ne 10 -or -not $cp.name) { continue }
                $list += @{ Id = [int]$cp.id; Name = [string]$cp.name; Author = [string]$cp.author; Github = [string]$cp.github; Owner = [string]$cp.owner; Note = [string]$cp.note; Gains = [double[]]$gg
                            Preamp = [Math]::Max($PRE_MIN, [Math]::Min($PRE_TOP, [double]$cp.preamp)); Bass = [bool]$cp.bass; Made = [string]$cp.made }
            }
            $Comm.Items = $list; $Comm.Loaded = $true
            # creators' public profiles, by their GitHub name
            $pmap = @{}
            if ($CommSync.Prof) {
                foreach ($pp in @($CommSync.Prof | ConvertFrom-Json)) {
                    $key0 = $(if ($pp.owner) { [string]$pp.owner } else { [string]$pp.github }); if (-not $key0) { continue }
                    $col0 = $(if ([string]$pp.color -match '^#[0-9A-Fa-f]{6}$') { [string]$pp.color } else { '#8F6BFF' })
                    $pmap[$key0.ToLowerInvariant()] = @{ Github = [string]$pp.github; Owner = [string]$pp.owner; User = [string]$pp.username; Display = [string]$pp.display; Bio = [string]$pp.bio
                        Artist = [string]$pp.artist; Link = [string]$pp.link; Color = $col0; Avatar = [string]$pp.avatar; Joined = [string]$pp.joined }
                }
            }
            $Comm.Profiles = $pmap
        } catch { $Comm.Error = 'The community list came back broken. Try again in a minute.' }
    }
    if ($S.View -eq 'Community') { Build-Community }
})
function New-CommText([string]$text, [string]$col, [double]$fs, $weight) {
    $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $text; $tb.Foreground = Brush $col; $tb.FontSize = $fs; $tb.TextWrapping = 'Wrap'
    if ($weight) { $tb.FontWeight = $weight }
    return $tb
}
function New-CommBtn([string]$text, [string]$tag, [bool]$hot) {
    $b = New-Object Windows.Controls.Button; $b.Style = $window.FindResource('Chip'); $b.Content = $text; $b.Tag = $tag
    $b.Margin = New-Object Windows.Thickness(0, 0, 6, 0)
    if ($hot) { Set-CommLook $b }
    $b.Add_Click({ param($src, $e) Do-Comm ([string]$src.Tag) })
    return $b
}
function New-CommBox([string]$hint, [string]$val, [int]$max) {
    $bxg = New-Object Windows.Controls.Grid; $bxg.Margin = New-Object Windows.Thickness(0, 0, 0, 7)
    $tb = New-Object Windows.Controls.TextBox; $tb.Height = 30; $tb.Padding = New-Object Windows.Thickness(9, 5, 9, 5); $tb.MaxLength = $max
    $tb.Background = Brush '#14FFFFFF'; $tb.Foreground = Brush '#E9E9F0'; $tb.BorderBrush = Brush '#40FFC65C'; $tb.CaretBrush = Brush '#FFFFFF'; $tb.FontSize = 12; $tb.VerticalContentAlignment = 'Center'
    $tb.Text = $val
    $ht = New-CommText $hint '#77747F' 12 $null; $ht.Margin = New-Object Windows.Thickness(11, 0, 0, 0); $ht.VerticalAlignment = 'Center'; $ht.IsHitTestVisible = $false
    $ht.Visibility = $(if ($val) { 'Collapsed' } else { 'Visible' })
    $tb.Tag = $ht
    $tb.Add_TextChanged({ param($src, $e) $src.Tag.Visibility = $(if ($src.Text) { 'Collapsed' } else { 'Visible' }) })
    [void]$bxg.Children.Add($tb); [void]$bxg.Children.Add($ht)
    return @{ Host = $bxg; Box = $tb }
}
function New-Spark($gains, [double]$w, [double]$h, [string]$col) {
    $cv = New-Object Windows.Controls.Grid; $cv.Width = $w; $cv.Height = $h
    $mid = New-Object Windows.Shapes.Line; $mid.X1 = 0; $mid.X2 = $w; $mid.Y1 = $h / 2; $mid.Y2 = $h / 2; $mid.Stroke = Brush '#1AFFFFFF'; $mid.StrokeThickness = 1
    $pl = New-Object Windows.Shapes.Polyline; $pl.StrokeThickness = 2; $pl.StrokeLineJoin = 'Round'; $pl.Stroke = Brush $col
    $pc = New-Object Windows.Media.PointCollection
    for ($i = 0; $i -lt 10; $i++) { $pc.Add((New-Object Windows.Point(($i * ($w - 4) / 9 + 2), ($h / 2 - [double]$gains[$i] / 12.0 * ($h / 2 - 2))))) }
    $pl.Points = $pc
    [void]$cv.Children.Add($mid); [void]$cv.Children.Add($pl)
    return $cv
}
$CommForm = @{}
function Build-Community {
    if ($Comm.Mode -eq 'profile') { Build-ProfilePage; return }
    if ($Comm.Mode -eq 'me') { Build-MyProfile; return }
    $L0 = $UI.CommList; $L0.Children.Clear()
    [void]$L0.Children.Add((New-MeStrip))
    $n = @($Comm.Items).Count
    $UI.CommSub.Text = $(if ($Comm.Busy -and -not $Comm.Loaded) { 'Loading...' } elseif ($Comm.Loaded) { [string]$n + ' preset' + $(if ($n -ne 1) { 's' } else { '' }) + ' shared by Unmusique listeners' } else { 'Shared by Unmusique listeners' })
    # --- the publish card, always at the top so sharing is one click away
    $pub = New-Object Windows.Controls.Border; $pub.CornerRadius = New-Object Windows.CornerRadius(14); $pub.Padding = New-Object Windows.Thickness(13, 11, 13, 11)
    $pub.BorderThickness = New-Object Windows.Thickness(1); $pub.BorderBrush = Brush '#55FFC65C'
    $pub.Background = New-Grad @(0, 0) @(1, 1) @(@((Col '#26FFC65C'), 0), @((Col '#14FF7A59'), 1))
    $ps = New-Object Windows.Controls.StackPanel; $pub.Child = $ps
    [void]$ps.Children.Add((New-CommText 'Share your EQ' '#FFE2A8' 13 ([Windows.FontWeights]::Bold)))
    $edName = (Profile-Label $S.Edit)
    [void]$ps.Children.Add((New-CommText ('Publish the ' + $edName + ' EQ you have now, so everyone using Unmusique can try it.') '#C9B89A' 11 $null))
    if ($Comm.PubOpen) {
        $fr = New-Object Windows.Controls.StackPanel; $fr.Margin = New-Object Windows.Thickness(0, 10, 0, 0)
        $CommForm.Name = New-CommBox 'Preset name' $(if ($S.Preset -and $S.Preset -ne 'Custom') { [string]$S.Preset } else { '' }) 32
        $CommForm.Author = New-CommBox 'Your name (shown on it)' $(if ($S.CommAuthor) { [string]$S.CommAuthor } else { Prof-Name }) 24
        $CommForm.Note = New-CommBox 'A short note, e.g. "for rap on earbuds" (optional)' '' 120
        foreach ($fb in $CommForm.Name, $CommForm.Author, $CommForm.Note) { [void]$fr.Children.Add($fb.Host) }
        $sp0 = New-Spark $S.Gains 200 34 $CommGold; $sp0.HorizontalAlignment = 'Left'; $sp0.Margin = New-Object Windows.Thickness(2, 0, 0, 8); [void]$fr.Children.Add($sp0)
        $br = New-Object Windows.Controls.WrapPanel
        [void]$br.Children.Add((New-CommBtn 'Publish to everyone' 'publish' $true)); [void]$br.Children.Add((New-CommBtn 'Cancel' 'pubclose' $false))
        [void]$fr.Children.Add($br)
        $how = New-CommText 'It goes out right from here (no account needed) with your profile''s name, and shows up for everyone within a few minutes.' '#8F8676' 10.5 $null
        $how.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$fr.Children.Add($how)
        [void]$ps.Children.Add($fr)
    } else {
        $pb = New-CommBtn ([string][char]0x2726 + '  Publish yours') 'pubopen' $true; $pb.HorizontalAlignment = 'Left'; $pb.Margin = New-Object Windows.Thickness(0, 9, 0, 0)
        [void]$ps.Children.Add($pb)
    }
    [void]$L0.Children.Add($pub)
    # --- search + sort
    $bar = New-Object Windows.Controls.Grid; $bar.Margin = New-Object Windows.Thickness(0, 12, 0, 8)
    $sb = New-CommBox 'Search presets or people' ([string]$Comm.Query) 40; $sb.Host.Margin = New-Object Windows.Thickness(0, 0, 112, 0)
    $sb.Box.Add_TextChanged({ param($src, $e) $script:Comm.Query = $src.Text; $commSearch.Stop(); $commSearch.Start() })
    [void]$bar.Children.Add($sb.Host)
    $so = New-Object Windows.Controls.StackPanel; $so.Orientation = 'Horizontal'; $so.HorizontalAlignment = 'Right'; $so.VerticalAlignment = 'Top'
    foreach ($sk in @(@('new', 'New'), @('az', 'A-Z'))) {
        $sbn = New-CommBtn $sk[1] ('sort|' + $sk[0]) $false; $sbn.Margin = New-Object Windows.Thickness(4, 0, 0, 0)
        if ($Comm.Sort -eq $sk[0]) { $sbn.Background = $window.FindResource('Chrome'); $sbn.Foreground = Brush '#0C0B10' }
        [void]$so.Children.Add($sbn)
    }
    [void]$bar.Children.Add($so)
    [void]$L0.Children.Add($bar)
    $script:CommSearchBox = $sb.Box
    $script:CommListAt = $L0.Children.Count
    Build-CommItems
}
function Build-CommItems {
    $L0 = $UI.CommList
    while ($L0.Children.Count -gt $CommListAt) { $L0.Children.RemoveAt($L0.Children.Count - 1) }
    if ($Comm.Error) {
        [void]$L0.Children.Add((New-CommText $Comm.Error '#FF9A8A' 11.5 $null))
        $rb = New-CommBtn 'Try again' 'refresh' $false; $rb.HorizontalAlignment = 'Left'; $rb.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$L0.Children.Add($rb); return
    }
    if ($Comm.Busy -and -not $Comm.Loaded) { [void]$L0.Children.Add((New-CommText 'Loading the community presets...' '#77747F' 11.5 $null)); return }
    $q = ([string]$Comm.Query).Trim().ToLowerInvariant()
    $items = @($Comm.Items | Where-Object { -not $q -or ([string]$_.Name).ToLowerInvariant().Contains($q) -or ([string]$_.Author).ToLowerInvariant().Contains($q) -or ([string]$_.Note).ToLowerInvariant().Contains($q) })
    if ($Comm.Sort -eq 'az') { $items = @($items | Sort-Object { [string]$_.Name }) }
    if (-not $items.Count) {
        [void]$L0.Children.Add((New-CommText $(if ($q) { 'Nothing matches that search.' } else { 'No presets yet - be the first to publish one!' }) '#77747F' 11.5 $null)); return
    }
    $ri = 0
    foreach ($it in $items) {
        if ($ri -ge 150) { break }
        $cd = New-Object Windows.Controls.Border; $cd.CornerRadius = New-Object Windows.CornerRadius(14); $cd.Background = Brush '#10FFFFFF'; $cd.BorderBrush = Brush '#14FFFFFF'
        $cd.BorderThickness = New-Object Windows.Thickness(1); $cd.Padding = New-Object Windows.Thickness(12, 10, 12, 10); $cd.Margin = New-Object Windows.Thickness(0, 0, 0, 8)
        $cs = New-Object Windows.Controls.StackPanel; $cd.Child = $cs
        $top = New-Object Windows.Controls.Grid
        $nt = New-Object Windows.Controls.StackPanel; $nt.Margin = New-Object Windows.Thickness(0, 0, 100, 0)
        $nm = New-CommText $it.Name '#F4F4F8' 13 ([Windows.FontWeights]::Bold); $nm.TextWrapping = 'NoWrap'; $nm.TextTrimming = 'CharacterEllipsis'; [void]$nt.Children.Add($nm)
        [void]$nt.Children.Add((New-CreatorRow $it))
        [void]$top.Children.Add($nt)
        $spk = New-Spark $it.Gains 92 32 $CommGold; $spk.HorizontalAlignment = 'Right'; $spk.VerticalAlignment = 'Center'; [void]$top.Children.Add($spk)
        [void]$cs.Children.Add($top)
        if ($it.Note) { $nn = New-CommText $it.Note '#A9A6B4' 11 $null; $nn.Margin = New-Object Windows.Thickness(0, 5, 0, 0); [void]$cs.Children.Add($nn) }
        $extra = @(); if ([Math]::Abs([double]$it.Preamp) -gt 0.05) { $extra += ('volume ' + (Pre-Pct ([double]$it.Preamp)) + '%') }; if ($it.Bass) { $extra += 'bass shelf' }
        if ($extra.Count) { $ex = New-CommText ($extra -join '  ·  ') '#77747F' 10.5 $null; $ex.Margin = New-Object Windows.Thickness(0, 3, 0, 0); [void]$cs.Children.Add($ex) }
        $bw = New-Object Windows.Controls.WrapPanel; $bw.Margin = New-Object Windows.Thickness(0, 9, 0, 0)
        [void]$bw.Children.Add((New-CommBtn 'Use it' ('use|' + $it.Id) $false)); [void]$bw.Children.Add((New-CommBtn 'Save to mine' ('save|' + $it.Id) $false))
        [void]$cs.Children.Add($bw)
        $rt = New-Object Windows.Media.TranslateTransform 0, 8; $cd.RenderTransform = $rt
        Keys $cd $OP @(@(0, 0), @(([Math]::Min(10, $ri) * 35), 0, 'Linear'), @((200 + [Math]::Min(10, $ri) * 35), 1, 'Soft'))
        Tween $rt $TY 8 0 300 ([Math]::Min(10, $ri) * 35) 'Out'
        [void]$L0.Children.Add($cd)
        $ri++
    }
}
# ---- creators and profiles in Community
function Creator-Key($it) { if ($it.Owner) { return ([string]$it.Owner).ToLowerInvariant() }; if ($it.Github) { return ([string]$it.Github).ToLowerInvariant() }; return '' }
function Get-CreatorOf($it) { $k = Creator-Key $it; if ($k) { return $Comm.Profiles[$k] }; return $null }
function Creator-Name($it, $pr) { if ($pr -and $pr.Display) { return [string]$pr.Display }; if ($it.Author) { return [string]$it.Author }; if ($it.Github) { return [string]$it.Github }; return 'someone' }
# "by" line with the creator's picture; click it to open their profile
function New-CreatorRow($it) {
    $pr = Get-CreatorOf $it
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.Margin = New-Object Windows.Thickness(0, 4, 0, 0)
    $nm = Creator-Name $it $pr
    $av = New-Avatar (Get-PubAvatar $(if ($pr) { $pr } else { @{ Github = [string]$it.Github } })) 18 $nm $(if ($pr) { $pr.Color } else { '#6E6B78' })
    $av.Margin = New-Object Windows.Thickness(0, 0, 6, 0); [void]$row.Children.Add($av)
    $t1 = New-CommText $nm '#E8C98A' 11 ([Windows.FontWeights]::SemiBold); $t1.TextWrapping = 'NoWrap'; $t1.VerticalAlignment = 'Center'; [void]$row.Children.Add($t1)
    if ($it.Made) { $t2 = New-CommText ('  ' + [char]0x00B7 + '  ' + $it.Made) '#77747F' 10.5 $null; $t2.TextWrapping = 'NoWrap'; $t2.VerticalAlignment = 'Center'; [void]$row.Children.Add($t2) }
    if (Creator-Key $it) {
        $row.Cursor = [Windows.Input.Cursors]::Hand; $row.Background = Brush '#01000000'; $row.Tag = (Creator-Key $it)
        $row.ToolTip = 'See ' + $nm + '''s profile and presets'
        $row.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-Comm ('prof|' + [string]$src.Tag) })
    }
    return $row
}
# a strip at the top of Community: you, with a way into your profile
function New-MeStrip {
    $bd = New-Object Windows.Controls.Border; $bd.CornerRadius = New-Object Windows.CornerRadius(14); $bd.Padding = New-Object Windows.Thickness(10, 8, 12, 8); $bd.Margin = New-Object Windows.Thickness(0, 0, 0, 10)
    $bd.Background = Brush '#10FFFFFF'; $bd.BorderBrush = Brush '#14FFFFFF'; $bd.BorderThickness = New-Object Windows.Thickness(1); $bd.Cursor = [Windows.Input.Cursors]::Hand
    $gr = New-Object Windows.Controls.Grid
    $av = New-Avatar (Get-MyAvatar) 34 (Prof-Name) (Prof-Colour); $av.HorizontalAlignment = 'Left'; [void]$gr.Children.Add($av)
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(44, 0, 70, 0); $sp.VerticalAlignment = 'Center'
    $n1 = New-CommText (Prof-Name) '#F4F4F8' 13 ([Windows.FontWeights]::Bold); $n1.TextWrapping = 'NoWrap'; $n1.TextTrimming = 'CharacterEllipsis'; [void]$sp.Children.Add($n1)
    $pf = Get-Prof
    [void]$sp.Children.Add((New-CommText $(if ($pf.User) { '@' + $pf.User } else { 'Set up your profile' }) '#8D8A98' 10.5 $null))
    [void]$gr.Children.Add($sp)
    $eb = New-CommBtn 'Profile' 'me' $false; $eb.HorizontalAlignment = 'Right'; $eb.VerticalAlignment = 'Center'; $eb.Margin = New-Object Windows.Thickness(0); [void]$gr.Children.Add($eb)
    $bd.Child = $gr
    $bd.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-Comm 'me' })
    return $bd
}
# someone's page: banner in their colour, picture, names, bio, and every preset they published
function Build-ProfilePage {
    $L0 = $UI.CommList; $L0.Children.Clear()
    $login = [string]$Comm.Who
    $pr = $Comm.Profiles[$login.ToLowerInvariant()]
    $mine = @($Comm.Items | Where-Object { (Creator-Key $_) -eq $login.ToLowerInvariant() })
    $nm = $(if ($pr -and $pr.Display) { $pr.Display } elseif ($mine.Count -and $mine[0].Author) { [string]$mine[0].Author } else { $login })
    $col = $(if ($pr) { $pr.Color } else { '#6E6B78' })
    $UI.CommSub.Text = $(if ($pr -and $pr.User) { '@' + $pr.User } else { 'Creator' })
    $card = New-Object Windows.Controls.Border; $card.CornerRadius = New-Object Windows.CornerRadius(16); $card.ClipToBounds = $true; $card.Margin = New-Object Windows.Thickness(0, 0, 0, 10)
    $card.Background = Brush '#12FFFFFF'; $card.BorderBrush = Brush '#16FFFFFF'; $card.BorderThickness = New-Object Windows.Thickness(1)
    $gp = New-Object Windows.Controls.Grid
    $ban = New-Object Windows.Controls.Border; $ban.Height = 58; $ban.VerticalAlignment = 'Top'; $ban.CornerRadius = New-Object Windows.CornerRadius(15, 15, 0, 0)
    $ban.Background = New-Grad @(0, 0) @(1, 1) @(@((Col $col), 0), @((Mix-Col (Col $col) 0.5 20 18 30), 1))
    [void]$gp.Children.Add($ban)
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness(14, 30, 14, 14)
    $av = New-Avatar (Get-PubAvatar $(if ($pr) { $pr } else { @{ Github = $(if ($login -match '^[0-9a-f]{16}$') { '' } else { $login }) } })) 64 $nm $col; $av.HorizontalAlignment = 'Left'; [void]$sp.Children.Add($av)
    $n1 = New-CommText $nm '#FFFFFF' 17 ([Windows.FontWeights]::Bold); $n1.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$sp.Children.Add($n1)
    $cnt = [string]$mine.Count + ' preset' + $(if ($mine.Count -ne 1) { 's' } else { '' })
    $hn = $(if ($pr -and $pr.User) { '@' + $pr.User + '  ' + [char]0x00B7 + '  ' + $cnt } else { $cnt })
    [void]$sp.Children.Add((New-CommText $hn '#9A97A6' 11 $null))
    if ($pr -and $pr.Bio) { $bi = New-CommText $pr.Bio '#D9D7E2' 12 $null; $bi.Margin = New-Object Windows.Thickness(0, 8, 0, 0); [void]$sp.Children.Add($bi) }
    if ($pr -and $pr.Artist) { $ar = New-CommText ([string][char]0x266B + '  Listening to ' + $pr.Artist) '#B9B6C4' 11 $null; $ar.Margin = New-Object Windows.Thickness(0, 6, 0, 0); [void]$sp.Children.Add($ar) }
    if ($pr -and $pr.Link -match '^https://') {
        $lk = New-CommText ($pr.Link -replace '^https://', '') (Mix-Col (Col $col) 0.4 255 255 255).ToString() 11 ([Windows.FontWeights]::SemiBold); $lk.Margin = New-Object Windows.Thickness(0, 6, 0, 0)
        $lk.Cursor = [Windows.Input.Cursors]::Hand; $lk.TextDecorations = [Windows.TextDecorations]::Underline; $lk.Tag = [string]$pr.Link; $lk.TextTrimming = 'CharacterEllipsis'; $lk.TextWrapping = 'NoWrap'
        $lk.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Open-Url ([string]$src.Tag) }); [void]$sp.Children.Add($lk)
    }
    if ($pr -and $pr.Joined) { $jn = New-CommText ('Joined ' + $pr.Joined) '#6E6B78' 10.5 $null; $jn.Margin = New-Object Windows.Thickness(0, 6, 0, 0); [void]$sp.Children.Add($jn) }
    [void]$gp.Children.Add($sp); $card.Child = $gp
    [void]$L0.Children.Add($card)
    $hd = New-CommText ('PRESETS BY ' + $nm.ToUpperInvariant()) '#77747F' 10.5 ([Windows.FontWeights]::SemiBold); $hd.Margin = New-Object Windows.Thickness(4, 4, 0, 8); [void]$L0.Children.Add($hd)
    $script:CommListAt = $L0.Children.Count
    if (-not $mine.Count) { [void]$L0.Children.Add((New-CommText 'No presets published yet.' '#77747F' 11.5 $null)); return }
    $saveQ = $Comm.Query; $Comm.Query = ''
    $saveItems = $Comm.Items; $Comm.Items = $mine
    try { Build-CommItems } finally { $Comm.Items = $saveItems; $Comm.Query = $saveQ }
}
$ProfForm = @{}
# your profile: picture, names, bio, colour; saved here, and "Publish" shares it with the Community
function Build-MyProfile {
    $L0 = $UI.CommList; $L0.Children.Clear()
    $UI.CommSub.Text = 'Your profile'
    $pf = Get-Prof
    $card = New-Object Windows.Controls.Border; $card.CornerRadius = New-Object Windows.CornerRadius(16); $card.Margin = New-Object Windows.Thickness(0, 0, 0, 10); $card.Padding = New-Object Windows.Thickness(14)
    $card.Background = New-Grad @(0, 0) @(1, 1) @(@((With-Alpha (Col (Prof-Colour)) 55), 0), @((Col '#10FFFFFF'), 1)); $card.BorderBrush = Brush '#18FFFFFF'; $card.BorderThickness = New-Object Windows.Thickness(1)
    $sp = New-Object Windows.Controls.StackPanel; $card.Child = $sp
    $top = New-Object Windows.Controls.Grid
    $av = New-Avatar (Get-MyAvatar) 72 (Prof-Name) (Prof-Colour); $av.HorizontalAlignment = 'Left'; $av.Cursor = [Windows.Input.Cursors]::Hand; $av.ToolTip = 'Change your picture'
    $av.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-Comm 'avatar' }); [void]$top.Children.Add($av)
    $bs = New-Object Windows.Controls.StackPanel; $bs.Margin = New-Object Windows.Thickness(86, 0, 0, 0); $bs.VerticalAlignment = 'Center'
    [void]$bs.Children.Add((New-CommBtn 'Change picture' 'avatar' $false))
    if ($pf.Avatar) { $rb = New-CommBtn 'Remove' 'avatarclear' $false; $rb.Margin = New-Object Windows.Thickness(0, 6, 0, 0); $rb.HorizontalAlignment = 'Left'; [void]$bs.Children.Add($rb) }
    [void]$top.Children.Add($bs); [void]$sp.Children.Add($top)
    $fields = @(@('Display', 'Display name', 32), @('User', 'Username (letters, numbers, _ )', 24), @('Bio', 'Bio: a line about you', 160), @('Artist', 'Favourite artist right now', 40), @('Link', 'A link (https://...), e.g. your socials', 120))
    $fw = New-Object Windows.Controls.StackPanel; $fw.Margin = New-Object Windows.Thickness(0, 12, 0, 0)
    foreach ($fd in $fields) { $bx = New-CommBox $fd[1] ([string]$pf[$fd[0]]) $fd[2]; $ProfForm[$fd[0]] = $bx.Box; [void]$fw.Children.Add($bx.Host) }
    [void]$sp.Children.Add($fw)
    [void]$sp.Children.Add((New-CommText 'Profile colour' '#ECECF2' 12 ([Windows.FontWeights]::SemiBold)))
    $cw = New-Object Windows.Controls.WrapPanel; $cw.Margin = New-Object Windows.Thickness(0, 6, 0, 4)
    foreach ($hx in $ProfColours) {
        $sw = New-Object Windows.Shapes.Ellipse; $sw.Width = 22; $sw.Height = 22; $sw.Margin = New-Object Windows.Thickness(0, 0, 7, 6); $sw.Fill = Brush $hx; $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $hx
        if ((Prof-Colour) -eq $hx) { $sw.Stroke = Brush '#FFFFFF'; $sw.StrokeThickness = 2.5 }
        $sw.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Do-Comm ('pcol|' + [string]$src.Tag) })
        [void]$cw.Children.Add($sw)
    }
    [void]$sp.Children.Add($cw)
    $br = New-Object Windows.Controls.WrapPanel; $br.Margin = New-Object Windows.Thickness(0, 6, 0, 0)
    [void]$br.Children.Add((New-CommBtn 'Save' 'psave' $false)); [void]$br.Children.Add((New-CommBtn ([string][char]0x2726 + '  Publish profile') 'ppub' $true))
    [void]$sp.Children.Add($br)
    $nt = New-CommText $(if ((Get-Prof).Published) { 'Published. Save keeps changes on this PC; Publish again to update your Community profile (it takes a few minutes). Only this PC can change it.' } else { 'Save keeps it on this PC (your welcome screen uses it too). Publish puts it in the Community right from here, picture included, no account needed. Only this PC can ever change it.' }) '#8F8676' 10.5 $null
    $nt.Margin = New-Object Windows.Thickness(0, 9, 0, 0); [void]$sp.Children.Add($nt)
    [void]$L0.Children.Add($card)
}
function Save-ProfForm {
    $pf = Get-Prof
    foreach ($k in @($ProfForm.Keys)) { $pf[$k] = ([string]$ProfForm[$k].Text).Trim() }
    $pf.User = ($pf.User -replace '[^A-Za-z0-9_]', '')
    if ($pf.Link -and $pf.Link -notmatch '^https://') { $pf.Link = 'https://' + ($pf.Link -replace '^[a-z]+://', '') }
    Queue-Save
}
$CommSearchBox = $null; $CommListAt = 0
$commSearch = New-Object Windows.Threading.DispatcherTimer
$commSearch.Interval = [TimeSpan]::FromMilliseconds(220)
$commSearch.Add_Tick({ $commSearch.Stop(); try { Build-CommItems } catch {} })
function Find-Comm([string]$id) { foreach ($it in $Comm.Items) { if ([string]$it.Id -eq $id) { return $it } }; return $null }
function Do-Comm([string]$act) {
    $pp = $act.Split('|', 2)
    switch ($pp[0]) {
        'prof'     { $Comm.Who = $pp[1]; $Comm.Mode = 'profile'; $Comm.Direct = $false; $UI.CommScroll.ScrollToTop(); Build-Community }
        'me'       { $Comm.Mode = 'me'; $Comm.Direct = $false; $UI.CommScroll.ScrollToTop(); Build-Community }
        'avatar'   { if ($Comm.Mode -eq 'me') { Save-ProfForm }; Pick-Avatar; Build-Community }
        'avatarclear' { Save-ProfForm; $old = [string](Get-Prof).Avatar; (Get-Prof).Avatar = ''; if ($old -and $old.StartsWith($DataDir)) { Remove-Item -LiteralPath $old -ErrorAction SilentlyContinue }; Queue-Save; Build-Community }
        'pcol'     { Save-ProfForm; (Get-Prof).Color = $pp[1]; Queue-Save; Build-Community }
        'psave'    { Save-ProfForm; Set-Note 'Profile saved'; Build-Community }
        'ppub' {
            Save-ProfForm
            $pf = Get-Prof
            if (-not $pf.User) { $ProfForm.User.BorderBrush = Brush $CommHot; [void]$ProfForm.User.Focus(); Set-Note 'Pick a username first'; return }
            # the username has to be free (or already yours)
            $taken = $Comm.Profiles.Values | Where-Object { $_.User -and $_.User.ToLowerInvariant() -eq ([string]$pf.User).ToLowerInvariant() -and $_.Owner -ne (Get-Identity).Owner } | Select-Object -First 1
            if ($taken) { $ProfForm.User.BorderBrush = Brush $CommHot; Set-Note ('@' + $pf.User + ' is taken, pick another username'); return }
            $data = [ordered]@{ username = $pf.User; display = $pf.Display; bio = $pf.Bio; artist = $pf.Artist; link = $pf.Link; color = (Prof-Colour); app = 'Unmusique ' + $AppVersion }
            $av0 = Get-MyAvatar; if ($av0) { $b64 = Get-AvatarB64 $av0; if ($b64) { $data.avatar_b64 = $b64 } } else { $data.avatar_clear = $true }
            Publish-Comm 'profile' $data
        }
        'pubopen'  { $Comm.PubOpen = $true; Build-Community }
        'pubclose' { $Comm.PubOpen = $false; Build-Community }
        'refresh'  { Fetch-Community }
        'sort'     { $Comm.Sort = $pp[1]; Build-Community }
        'use' {
            $it = Find-Comm $pp[1]; if (-not $it) { return }
            $S.Preamp = [double]$it.Preamp; $S.Bass = [bool]$it.Bass; $S.Preset = 'Custom'
            Tween-To $it.Gains; try { Update-Preamp } catch {}; Build-Chips; Queue-Save
            try { Refresh-Big -Force } catch {}
            Set-Note ('Now using "' + $it.Name + '" on the ' + (Profile-Label $S.Edit) + ' EQ')
            if ($BigEq) { Big-Note ('Using "' + $it.Name + '" by ' + $it.Author) }
        }
        'save' {
            $it = Find-Comm $pp[1]; if (-not $it) { return }
            $pn = [string]$it.Name; if ($BuiltIn.Contains($pn) -or $pn -eq 'Custom' -or $UserPresets.Contains($pn)) { $pn = $pn + ' (' + $(if ($it.Author) { $it.Author } else { 'community' }) + ')' }
            $UserPresets[$pn] = @{ Gains = [double[]]$it.Gains.Clone(); Bass = [bool]$it.Bass }; Save-Presets; Build-Chips
            try { Refresh-Big -Force } catch {}
            if ($BigEq) { Big-Note ('Saved "' + $pn + '" to your presets') }
        }
        'publish' {
            $nm = ([string]$CommForm.Name.Box.Text).Trim(); $au = ([string]$CommForm.Author.Box.Text).Trim(); $nt = ([string]$CommForm.Note.Box.Text).Trim()
            if (-not $nm) { $CommForm.Name.Box.BorderBrush = Brush $CommHot; [void]$CommForm.Name.Box.Focus(); return }
            $S.CommAuthor = $au; Queue-Save
            $data = [ordered]@{ name = $nm; author = $au; username = [string](Get-Prof).User; note = $nt; gains = @($S.Gains | ForEach-Object { [Math]::Round([double]$_, 1) }); preamp = [Math]::Round([double]$S.Preamp, 1); bass = [bool]$S.Bass; app = 'Unmusique ' + $AppVersion }
            Publish-Comm 'preset' $data
            $Comm.PubOpen = $false; Build-Community
        }
    }
}

# ------------------------------------------------------------------ full-size EQ window (the original Thornveil mixer, in the Unmusique look)
# Big boost slider, a large draggable EQ graph, presets with save / delete / reset / export / import, Bass lift and a power button.
# It shares every setting with the widget's EQ, so changes in either show up in both straight away.
$bigEqXaml = @'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      x:Name="EqWing" Width="884" Height="468" HorizontalAlignment="Left" VerticalAlignment="Top" Opacity="0">
  <Grid.Resources>
    <!-- tooltips: dark rounded glass that fades and rises in, instead of the plain white box -->
    <Style TargetType="ToolTip">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Placement" Value="Top"/>
      <Setter Property="VerticalOffset" Value="-2"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border x:Name="tb" Margin="12" CornerRadius="10" Background="#F2141217" BorderBrush="#30FFFFFF" BorderThickness="1"
                  Padding="11,7" MaxWidth="270" Opacity="0" RenderTransformOrigin="0.5,1">
            <Border.RenderTransform><TransformGroup><ScaleTransform x:Name="ts" ScaleX="0.96" ScaleY="0.96"/><TranslateTransform x:Name="tt" Y="5"/></TransformGroup></Border.RenderTransform>
            <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.55" Color="#000000"/></Border.Effect>
            <ContentPresenter TextElement.Foreground="#ECECF2" TextElement.FontSize="11.5" TextElement.FontWeight="SemiBold">
              <ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsOpen" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="tb" Storyboard.TargetProperty="Opacity" From="0" To="1" Duration="0:0:0.16"/>
                <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="Y" From="5" To="0" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleX" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleY" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <LinearGradientBrush x:Key="Chrome" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#FFFFFF" Offset="0"/><GradientStop Color="#DDDDE6" Offset="0.42"/><GradientStop Color="#8A8A96" Offset="0.52"/>
      <GradientStop Color="#D2D2DC" Offset="0.74"/><GradientStop Color="#FFFFFF" Offset="1"/>
    </LinearGradientBrush>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <Style x:Key="Glass" TargetType="Border">
      <Setter Property="Background" Value="#12FFFFFF"/><Setter Property="BorderBrush" Value="#10FFFFFF"/>
      <Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="14"/>
    </Style>
    <Style x:Key="BRound" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Cursor" Value="Hand"/><Setter Property="Foreground" Value="#ECECF2"/><Setter Property="Background" Value="#1FFFFFFF"/>
      <Setter Property="Width" Value="34"/><Setter Property="Height" Value="34"/><Setter Property="FontFamily" Value="{StaticResource Icons}"/><Setter Property="FontSize" Value="13"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="Button">
          <Grid RenderTransformOrigin="0.5,0.5">
            <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
            <Ellipse Fill="{TemplateBinding Background}"/><Ellipse x:Name="h" Fill="#24FFFFFF" Opacity="0"/>
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
              <Trigger.ExitActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.3"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
            </Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.88" Duration="0:0:0.08"/>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.88" Duration="0:0:0.08"/>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
              <Trigger.ExitActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2"/>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2"/>
              </Storyboard></BeginStoryboard></Trigger.ExitActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style x:Key="BBtn" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Foreground" Value="#E4E4EC"/><Setter Property="Background" Value="#1FFFFFFF"/>
      <Setter Property="FontSize" Value="12.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,8,8"/><Setter Property="Padding" Value="14,7"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="Button">
          <Grid RenderTransformOrigin="0.5,0.5">
            <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
            <Border CornerRadius="14" Background="{TemplateBinding Background}" BorderBrush="#22FFFFFF" BorderThickness="1"/>
            <Border x:Name="h" CornerRadius="14" Background="#1CFFFFFF" Opacity="0"/>
            <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
              <Trigger.ExitActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.3"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
            </Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.94" Duration="0:0:0.08"/>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.94" Duration="0:0:0.08"/>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
              <Trigger.ExitActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2"/>
                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2"/>
              </Storyboard></BeginStoryboard></Trigger.ExitActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="4"/><Setter Property="MinWidth" Value="4"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ScrollBar">
          <Track x:Name="PART_Track" IsDirectionReversed="True">
            <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
              <Border CornerRadius="2" Background="#40FFFFFF" MinHeight="20"/>
            </ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
          </Track>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style x:Key="BRow" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Cursor" Value="Hand"/><Setter Property="Foreground" Value="#E4E4EC"/><Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="Button">
          <Grid>
            <Border CornerRadius="11" Background="{TemplateBinding Background}"/>
            <Border x:Name="h" CornerRadius="11" Background="#14FFFFFF" Opacity="0"/>
            <ContentPresenter Margin="10,8,12,8"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.12"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
              <Trigger.ExitActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
    <Style x:Key="BIcon" TargetType="Button" BasedOn="{StaticResource BBtn}">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/><Setter Property="FontSize" Value="11"/>
      <Setter Property="Width" Value="34"/><Setter Property="Height" Value="30"/><Setter Property="Padding" Value="0"/>
      <Setter Property="Margin" Value="6,0,0,0"/><Setter Property="HorizontalContentAlignment" Value="Center"/>
    </Style>
  </Grid.Resources>
      <Grid Margin="22,16,22,16">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- header: same as the widget's EQ page -->
        <Grid Grid.Row="0" x:Name="BHeader" Background="Transparent" Margin="0,0,0,12">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Button x:Name="BClose" Style="{StaticResource BRound}" Content="&#xE76B;" ToolTip="Fold the EQ back in"/>
          <!-- the status shrinks (with ...) before anything else gets pushed out -->
          <DockPanel Grid.Column="1" VerticalAlignment="Center" Margin="10,0,12,0" LastChildFill="True">
            <TextBlock DockPanel.Dock="Left" Text="Equalizer" Foreground="#F4F4F8" FontSize="16" FontWeight="Bold" VerticalAlignment="Center"/>
            <Ellipse DockPanel.Dock="Left" x:Name="BDot" Width="7" Height="7" Fill="#7CF2A6" VerticalAlignment="Center" Margin="14,1,7,0">
              <Ellipse.Effect><DropShadowEffect x:Name="BDotGlow" BlurRadius="8" ShadowDepth="0" Color="#7CF2A6" Opacity="0.9"/></Ellipse.Effect>
            </Ellipse>
            <TextBlock x:Name="BLive" Text="" Foreground="#A9A6B4" FontSize="12" VerticalAlignment="Center" HorizontalAlignment="Left" TextTrimming="CharacterEllipsis"/>
          </DockPanel>
          <Border Grid.Column="2" x:Name="BRow1" Visibility="Collapsed" CornerRadius="16" Background="#12FFFFFF" BorderBrush="#10FFFFFF" BorderThickness="1" Padding="3"
                  HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,0,12,0">
            <StackPanel x:Name="BTargets" Orientation="Horizontal"/>
          </Border>
          <Border Grid.Column="3" x:Name="BSwitch" Width="44" Height="24" CornerRadius="12" Cursor="Hand" VerticalAlignment="Center" ToolTip="EQ on / off">
            <Ellipse x:Name="BKnob" Width="18" Height="18" HorizontalAlignment="Left" Margin="23,0,0,0"/>
          </Border>
        </Grid>

        <!-- mixer -->
        <Grid Grid.Row="1" x:Name="BMixer">
          <Grid.ColumnDefinitions><ColumnDefinition Width="148"/><ColumnDefinition Width="12"/><ColumnDefinition Width="116"/><ColumnDefinition Width="12"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
          <!-- channels: pick one to edit; each has its own volume, live meter and mute -->
          <Border Grid.Column="0" Style="{StaticResource Glass}" x:Name="BChanPanel" Padding="6,8,6,6">
            <ScrollViewer VerticalScrollBarVisibility="Hidden" HorizontalScrollBarVisibility="Disabled">
              <StackPanel x:Name="BChanList"/>
            </ScrollViewer>
          </Border>
          <Border Grid.Column="2" Style="{StaticResource Glass}" x:Name="BVolPanel">
            <Grid Margin="0,14,0,12">
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="Boost" Foreground="#D9D7E2" FontSize="12.5" FontWeight="SemiBold" HorizontalAlignment="Center"/>
              <Grid x:Name="BVolTrack" Grid.Row="1" Width="48" Margin="0,10" Background="Transparent" Cursor="Hand">
                <Border Width="5" CornerRadius="2.5" Background="#26FFFFFF"/>
                <Border x:Name="BVolFill" Width="5" CornerRadius="2.5" VerticalAlignment="Bottom" Height="9"/>
                <Ellipse x:Name="BVolThumb" Width="18" Height="18" VerticalAlignment="Bottom" Fill="#FFFFFF">
                  <Ellipse.Effect><DropShadowEffect x:Name="BVolGlow" BlurRadius="8" ShadowDepth="0" Color="#000000" Opacity="0.5"/></Ellipse.Effect>
                </Ellipse>
              </Grid>
              <StackPanel Grid.Row="2" HorizontalAlignment="Center">
                <TextBlock x:Name="BVolText" Text="100%" FontSize="22" FontWeight="Bold" Foreground="{StaticResource Chrome}" HorizontalAlignment="Center">
                  <TextBlock.Effect><DropShadowEffect BlurRadius="12" ShadowDepth="0" Color="#FFFFFF" Opacity="0.18"/></TextBlock.Effect>
                </TextBlock>
                <TextBlock x:Name="BVolDb" Text="+0.0 dB" Foreground="#9C99A8" FontSize="11.5" HorizontalAlignment="Center"/>
              </StackPanel>
            </Grid>
          </Border>
          <Border Grid.Column="4" Style="{StaticResource Glass}" x:Name="BGraphPanel" ClipToBounds="True"
                  ToolTip="Drag a point  ·  double-click to reset it  ·  scroll a point for fine steps, anywhere else for boost">
            <Grid>
              <Canvas x:Name="BGraph" Background="Transparent" Margin="6" ClipToBounds="True"/>
              <TextBlock x:Name="BStatus" Text="" Foreground="#A9A6B4" FontSize="11" HorizontalAlignment="Right" VerticalAlignment="Top"
                         Margin="0,8,14,0" IsHitTestVisible="False"/>
            </Grid>
          </Border>
        </Grid>

        <!-- toolbar -->
        <Grid Grid.Row="2" x:Name="BToolRow" Margin="0,12,0,0">
          <WrapPanel x:Name="BTools" VerticalAlignment="Center">
            <WrapPanel.Resources>
              <Style TargetType="Button" BasedOn="{StaticResource BBtn}">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
                <Setter Property="Padding" Value="12,6"/><Setter Property="FontSize" Value="12"/><Setter Property="Margin" Value="0,0,6,6"/>
              </Style>
            </WrapPanel.Resources>
            <Button FocusVisualStyle="{x:Null}" x:Name="BPresetBtn" MinWidth="140" HorizontalContentAlignment="Stretch">
              <Grid MinWidth="112">
                <TextBlock x:Name="BPresetName" Text="Flat" HorizontalAlignment="Left" TextTrimming="CharacterEllipsis" MaxWidth="100"/>
                <TextBlock x:Name="BPresetChev" Text="&#xE70E;" FontFamily="{StaticResource Icons}" FontSize="9" HorizontalAlignment="Right" VerticalAlignment="Center"
                           Foreground="#A9A6B4" RenderTransformOrigin="0.5,0.5"><TextBlock.RenderTransform><RotateTransform x:Name="BPresetChevRot"/></TextBlock.RenderTransform></TextBlock>
              </Grid>
            </Button>
            <Grid Margin="0,0,6,6">
              <TextBox x:Name="BNameBox" Width="112" Height="30" Padding="9,5" Background="#14FFFFFF" Foreground="#E9E9F0"
                       BorderBrush="#2AFFFFFF" CaretBrush="#FFFFFF" FontSize="12" VerticalContentAlignment="Center"/>
              <TextBlock x:Name="BNameHint" Text="Preset name" Foreground="#77747F" FontSize="12" Margin="11,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid>
            <Button FocusVisualStyle="{x:Null}" x:Name="BSave" Content="+ Save"/>
            <Button FocusVisualStyle="{x:Null}" x:Name="BDelete" Content="&#x2212; Delete"/>
            <Button FocusVisualStyle="{x:Null}" x:Name="BReset" Content="Reset"/>
            <Button FocusVisualStyle="{x:Null}" x:Name="BExport" Content="Export"/>
            <Button FocusVisualStyle="{x:Null}" x:Name="BImport" Content="Import"/>
            <Button FocusVisualStyle="{x:Null}" x:Name="BCommunity" Content="&#x2726;  Community presets"/>
          </WrapPanel>
          <Popup x:Name="BPresetPopup" PlacementTarget="{Binding ElementName=BPresetBtn}" Placement="Top" VerticalOffset="8" HorizontalOffset="-14"
                 AllowsTransparency="True" StaysOpen="False" PopupAnimation="None">
            <Border Margin="14" Background="#F5141217" BorderBrush="#30FFFFFF" BorderThickness="1" CornerRadius="16" Padding="6" Width="268">
              <Border.Effect><DropShadowEffect BlurRadius="22" ShadowDepth="4" Opacity="0.6" Color="#000000"/></Border.Effect>
              <ScrollViewer MaxHeight="300" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel x:Name="BPresetList"/>
              </ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </Grid>
</Grid>
'@
$BigEq = $null
$BU = @{}
$BEQ = @{ W = 0; H = 0; PadL = 50; PadR = 22; PadT = 22; PadB = 34; Curve = $null; Fill = $null; Nodes = @(); Scales = @(); Tip = $null; TipText = $null
          Drag = -1; Hover = -1; Sig = ''; AccSig = ''; VolDrag = $false; IntroAt = [DateTime]::MinValue; DelArm = ''; DelAt = [DateTime]::MinValue; Side = ''; Moving = $false; MoveFrom = $null; MoveL = 0.0; MoveT = 0.0; HomeL = $null }

function BX([double]$f) { $BEQ.PadL + 10 + [Math]::Log10($f / 32.0) / [Math]::Log10(16000 / 32.0) * ($BEQ.W - $BEQ.PadL - $BEQ.PadR - 20) }
function BY([double]$db) { $BEQ.PadT + ($EQ_MAX - $db) / (2 * $EQ_MAX) * ($BEQ.H - $BEQ.PadT - $BEQ.PadB) }
function BGain([double]$y) { $EQ_MAX - ($y - $BEQ.PadT) / ($BEQ.H - $BEQ.PadT - $BEQ.PadB) * (2 * $EQ_MAX) }
function BNear([double]$x) {
    $best = 0; $bd = 1e9
    for ($bi = 0; $bi -lt 10; $bi++) { $dd = [Math]::Abs((BX $Freqs[$bi]) - $x); if ($dd -lt $bd) { $bd = $dd; $best = $bi } }
    return $best
}
# 0..1 while the curve rises in on opening
function Big-Intro {
    $t = ([DateTime]::Now - $BEQ.IntroAt).TotalMilliseconds
    if ($t -ge 700) { return 1.0 }
    if ($t -le 0) { return 0.0 }
    $q = $t / 700.0; return 1 - [Math]::Pow(1 - $q, 3)
}

function Build-BigGraph {
    if (-not $BigEq) { return }
    $bc2 = $BU.BGraph
    $bc2.UpdateLayout()
    $BEQ.W = $bc2.ActualWidth; $BEQ.H = $bc2.ActualHeight
    if ($BEQ.W -le 40 -or $BEQ.H -le 40) { return }
    $bc2.Children.Clear()
    $acc = Acc
    $BEQ.AccSig = $acc
    # dB grid with labels
    foreach ($gdb in 12, 6, 0, -6, -12) {
        $gl = New-Object Windows.Shapes.Line
        $gl.X1 = $BEQ.PadL; $gl.X2 = $BEQ.W - $BEQ.PadR; $gl.Y1 = (BY $gdb); $gl.Y2 = $gl.Y1
        $gl.Stroke = Brush $(if ($gdb -eq 0) { '#2EFFFFFF' } else { '#12FFFFFF' }); $gl.StrokeThickness = 1
        if ($gdb -ne 0) { $gl.StrokeDashArray = [Windows.Media.DoubleCollection]::Parse('3 5') }
        [void]$bc2.Children.Add($gl)
        $glt = New-Object Windows.Controls.TextBlock
        $glt.Text = $(if ($gdb -gt 0) { '+' + $gdb } elseif ($gdb -eq 0) { '0 dB' } else { [string]$gdb })
        $glt.Foreground = Brush '#77747F'; $glt.FontSize = 10.5; $glt.FontWeight = [Windows.FontWeights]::SemiBold
        $glt.Width = 40; $glt.TextAlignment = 'Right'
        [Windows.Controls.Canvas]::SetLeft($glt, 2); [Windows.Controls.Canvas]::SetTop($glt, (BY $gdb) - 8)
        [void]$bc2.Children.Add($glt)
    }
    # band columns with frequency labels
    for ($bi = 0; $bi -lt 10; $bi++) {
        $bx0 = BX $Freqs[$bi]
        $col = New-Object Windows.Shapes.Rectangle
        $col.Width = 3; $col.Height = ($BEQ.H - $BEQ.PadT - $BEQ.PadB); $col.RadiusX = 1.5; $col.RadiusY = 1.5; $col.Fill = Brush '#16FFFFFF'
        [Windows.Controls.Canvas]::SetLeft($col, $bx0 - 1.5); [Windows.Controls.Canvas]::SetTop($col, $BEQ.PadT)
        [void]$bc2.Children.Add($col)
        $ft = New-Object Windows.Controls.TextBlock
        $ft.Text = $FreqLabels[$bi] + $(if ($bi -lt 5) { ' Hz' } else { 'Hz' }); $ft.Foreground = Brush '#8D8A98'; $ft.FontSize = 11; $ft.FontWeight = [Windows.FontWeights]::SemiBold
        $ft.Width = 56; $ft.TextAlignment = 'Center'
        [Windows.Controls.Canvas]::SetLeft($ft, $bx0 - 28); [Windows.Controls.Canvas]::SetTop($ft, $BEQ.H - $BEQ.PadB + 9)
        [void]$bc2.Children.Add($ft)
    }
    # the area under the curve takes the accent colour
    $bfill = New-Object Windows.Shapes.Path
    $bfb = New-Object Windows.Media.LinearGradientBrush
    $bfb.StartPoint = New-Object Windows.Point(0, 0); $bfb.EndPoint = New-Object Windows.Point(0, 1)
    $bfb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#30FFFFFF'), 0)))
    $bfb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#00FFFFFF'), 1)))
    $bfill.Fill = $bfb; $bfill.IsHitTestVisible = $false
    [void]$bc2.Children.Add($bfill); $BEQ.Fill = $bfill
    $bcurve = New-Object Windows.Shapes.Path
    $bcurve.Stroke = Brush '#F4F4F8'; $bcurve.StrokeThickness = 2.4; $bcurve.StrokeLineJoin = 'Round'
    $bcurve.StrokeStartLineCap = 'Round'; $bcurve.StrokeEndLineCap = 'Round'; $bcurve.IsHitTestVisible = $false
    $bcg = New-Object Windows.Media.Effects.DropShadowEffect
    $bcg.BlurRadius = 10; $bcg.ShadowDepth = 0; $bcg.Color = Col '#FFFFFF'; $bcg.Opacity = 0.45
    $bcurve.Effect = $bcg
    [void]$bc2.Children.Add($bcurve); $BEQ.Curve = $bcurve
    $BEQ.Nodes = @(); $BEQ.Scales = @()
    for ($bi = 0; $bi -lt 10; $bi++) {
        $nd = New-Object Windows.Shapes.Ellipse
        $nd.Width = 14; $nd.Height = 14; $nd.Fill = Brush '#FFFFFF'; $nd.Stroke = Brush '#33000000'; $nd.StrokeThickness = 1; $nd.IsHitTestVisible = $false
        $nsh = New-Object Windows.Media.Effects.DropShadowEffect
        $nsh.BlurRadius = 12; $nsh.ShadowDepth = 0; $nsh.Color = Col '#000000'; $nsh.Opacity = 0.7
        $nd.Effect = $nsh
        $nst = New-Object Windows.Media.ScaleTransform 1, 1
        $nd.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $nd.RenderTransform = $nst
        [void]$bc2.Children.Add($nd)
        $BEQ.Nodes += $nd; $BEQ.Scales += $nst
    }
    $btip = New-Object Windows.Controls.Border
    $btip.CornerRadius = New-Object Windows.CornerRadius(9)
    $btip.Background = Brush '#F0141118'; $btip.BorderBrush = Brush '#44FFFFFF'; $btip.BorderThickness = New-Object Windows.Thickness(1)
    $btip.Padding = New-Object Windows.Thickness(9, 4, 9, 4); $btip.Opacity = 0; $btip.IsHitTestVisible = $false
    $btt = New-Object Windows.Controls.TextBlock
    $btt.Foreground = Brush '#F2F2F6'; $btt.FontSize = 11.5; $btt.FontWeight = [Windows.FontWeights]::SemiBold
    $btip.Child = $btt
    [void]$bc2.Children.Add($btip); $BEQ.Tip = $btip; $BEQ.TipText = $btt
    Update-BigGraph
}

function Update-BigGraph {
    if (-not $BigEq -or -not $BEQ.Curve) { return }
    $ik = Big-Intro
    $gv = @(); for ($bi = 0; $bi -lt 10; $bi++) { $gv += [double]$S.Gains[$bi] * $ik }
    $pts = New-Object 'System.Collections.Generic.List[Windows.Point]'
    $pts.Add((New-Object Windows.Point($BEQ.PadL, (BY $gv[0]))))
    for ($bi = 0; $bi -lt 10; $bi++) { $pts.Add((New-Object Windows.Point((BX $Freqs[$bi]), (BY $gv[$bi])))) }
    $pts.Add((New-Object Windows.Point(($BEQ.W - $BEQ.PadR), (BY $gv[9]))))
    $np = $pts.Count
    $fig = New-Object Windows.Media.PathFigure
    $fig.StartPoint = $pts[0]
    for ($bi = 0; $bi -lt $np - 1; $bi++) {
        $q0 = $pts[[Math]::Max(0, $bi - 1)]; $q1 = $pts[$bi]; $q2 = $pts[$bi + 1]; $q3 = $pts[[Math]::Min($np - 1, $bi + 2)]
        $k1 = New-Object Windows.Point(($q1.X + ($q2.X - $q0.X) / 6.0), ($q1.Y + ($q2.Y - $q0.Y) / 6.0))
        $k2 = New-Object Windows.Point(($q2.X - ($q3.X - $q1.X) / 6.0), ($q2.Y - ($q3.Y - $q1.Y) / 6.0))
        $fig.Segments.Add((New-Object Windows.Media.BezierSegment($k1, $k2, $q2, $true)))
    }
    $lgeo = New-Object Windows.Media.PathGeometry; $lgeo.Figures.Add($fig); $BEQ.Curve.Data = $lgeo
    $afig = $fig.Clone()
    $ybot = $BEQ.H - $BEQ.PadB
    $afig.Segments.Add((New-Object Windows.Media.LineSegment((New-Object Windows.Point(($BEQ.W - $BEQ.PadR), $ybot)), $false)))
    $afig.Segments.Add((New-Object Windows.Media.LineSegment((New-Object Windows.Point($BEQ.PadL, $ybot)), $false)))
    $afig.IsClosed = $true
    $ageo = New-Object Windows.Media.PathGeometry; $ageo.Figures.Add($afig); $BEQ.Fill.Data = $ageo
    $alpha = $(if ($S.Enabled) { 1.0 } else { 0.32 })
    $BEQ.Curve.Opacity = $alpha; $BEQ.Fill.Opacity = $alpha
    for ($bi = 0; $bi -lt 10; $bi++) {
        [Windows.Controls.Canvas]::SetLeft($BEQ.Nodes[$bi], (BX $Freqs[$bi]) - 7)
        [Windows.Controls.Canvas]::SetTop($BEQ.Nodes[$bi], (BY $gv[$bi]) - 7)
        $BEQ.Nodes[$bi].Opacity = $alpha
    }
}
function Big-Hover([int]$hi) {
    if ($hi -eq $BEQ.Hover) { return }
    if ($BEQ.Hover -ge 0 -and $BEQ.Hover -lt $BEQ.Scales.Count) {
        $os = $BEQ.Scales[$BEQ.Hover]; Anim $os ([Windows.Media.ScaleTransform]::ScaleXProperty) 1 200; Anim $os ([Windows.Media.ScaleTransform]::ScaleYProperty) 1 200
    }
    $BEQ.Hover = $hi
    if ($hi -ge 0 -and $hi -lt $BEQ.Scales.Count) {
        $ns = $BEQ.Scales[$hi]; Anim $ns ([Windows.Media.ScaleTransform]::ScaleXProperty) 1.45 220 0 'Back'; Anim $ns ([Windows.Media.ScaleTransform]::ScaleYProperty) 1.45 220 0 'Back'
    }
}
function Big-Tip([int]$ti) {
    if (-not $BEQ.Tip) { return }
    $gdb = [double]$S.Gains[$ti]
    $BEQ.TipText.Text = $FreqLabels[$ti] + ' Hz   ' + $(if ($gdb -gt 0) { '+' } else { '' }) + $gdb.ToString('0.0', $inv) + ' dB'
    $BEQ.Tip.UpdateLayout()
    $tipX = [Math]::Max(4, [Math]::Min($BEQ.W - $BEQ.Tip.ActualWidth - 4, (BX $Freqs[$ti]) - $BEQ.Tip.ActualWidth / 2))
    $tipY = (BY $gdb) - 40; if ($tipY -lt 2) { $tipY = (BY $gdb) + 18 }
    [Windows.Controls.Canvas]::SetLeft($BEQ.Tip, $tipX); [Windows.Controls.Canvas]::SetTop($BEQ.Tip, $tipY)
    if ($BEQ.Tip.Opacity -lt 1) { Anim $BEQ.Tip $OP 1 140 }
}
function Big-HideTip { if ($BEQ.Tip) { Anim $BEQ.Tip $OP 0 220 } }
function Big-SetGain([int]$gi, [double]$db) {
    $db = [Math]::Round([Math]::Min($EQ_MAX, [Math]::Max(-$EQ_MAX, $db)) * 2) / 2
    if ($S.Gains[$gi] -eq $db) { return }
    $S.Gains[$gi] = $db
    Mark-Custom; Update-Graph; Update-BigGraph; Big-Tip $gi; Queue-Save
}

function Update-BigVol {
    if (-not $BigEq) { return }
    $vh = $BU.BVolTrack.ActualHeight
    if ($vh -le 30) { return }
    $frac = (Pre-Frac ([double]$S.Preamp)) * (Big-Intro)
    $BU.BVolFill.Height = 9 + $frac * ($vh - 18)
    $BU.BVolThumb.Margin = New-Object Windows.Thickness(0, 0, 0, ($frac * ($vh - 18)))
    $pct = Pre-Pct ([double]$S.Preamp)
    $BU.BVolText.Text = $(if ($pct -le 0) { 'Muted' } else { [string]$pct + '%' })
    $BU.BVolDb.Text = Pre-Db ([double]$S.Preamp)
}
function Big-VolFromY([double]$y) {
    $vh = $BU.BVolTrack.ActualHeight
    if ($vh -le 30) { return }
    $v = 1 - ([double]$y - 9) / ($vh - 18)
    $S.Preamp = Pre-FromFrac $v
    Update-Preamp; Update-BigVol; Queue-Save
}

function Build-BigPresets {
    # a clean list: a section for the built-in presets and one for yours; each row shows a tiny preview of
    # its curve, and the one in use is lit in the album colour with a check
    $BU.BPresetList.Children.Clear()
    $acc = Acc
    $sections = @(@('PRESETS', @($BuiltIn.Keys), $BuiltIn), @('YOURS', @($UserPresets.Keys), $UserPresets))
    $ri = 0
    foreach ($sec in $sections) {
        if (-not $sec[1].Count) { continue }
        $hd = New-Object Windows.Controls.TextBlock
        $hd.Text = $sec[0]; $hd.Foreground = Brush '#77747F'; $hd.FontSize = 10; $hd.FontWeight = [Windows.FontWeights]::SemiBold
        $hd.Margin = New-Object Windows.Thickness(12, $(if ($ri) { 10 } else { 4 }), 0, 4)
        [void]$BU.BPresetList.Children.Add($hd)
        foreach ($pk in $sec[1]) {
            $on = ([string]$S.Preset -eq [string]$pk)
            $row = New-Object Windows.Controls.Button
            $row.Style = $BigEq.FindResource('BRow'); $row.Tag = [string]$pk
            $row.HorizontalContentAlignment = 'Stretch'
            if ($on) { $row.Background = Brush (Acc '33') }
            $rg = New-Object Windows.Controls.Grid
            foreach ($cw in 20, -1, 64) {
                $cd = New-Object Windows.Controls.ColumnDefinition
                $cd.Width = $(if ($cw -lt 0) { New-Object Windows.GridLength(1, 'Star') } else { New-Object Windows.GridLength($cw) })
                $rg.ColumnDefinitions.Add($cd)
            }
            $ck = New-Object Windows.Controls.TextBlock
            $ck.Text = $(if ($on) { [string][char]0xE73E } else { '' }); $ck.FontFamily = $BigEq.FindResource('Icons'); $ck.FontSize = 11
            $ck.Foreground = Brush $acc; $ck.VerticalAlignment = 'Center'
            [void]$rg.Children.Add($ck)
            $nm = New-Object Windows.Controls.TextBlock
            $nm.Text = [string]$pk; $nm.FontSize = 12.5; $nm.FontWeight = $(if ($on) { [Windows.FontWeights]::Bold } else { [Windows.FontWeights]::SemiBold })
            $nm.Foreground = Brush $(if ($on) { '#FFFFFF' } else { '#D9D7E2' }); $nm.VerticalAlignment = 'Center'; $nm.TextTrimming = 'CharacterEllipsis'
            [Windows.Controls.Grid]::SetColumn($nm, 1); [void]$rg.Children.Add($nm)
            # the preset's curve in miniature
            $pg = @($sec[2][$pk].Gains)
            $spark = New-Object Windows.Shapes.Polyline
            $spark.StrokeThickness = 1.6; $spark.StrokeLineJoin = 'Round'; $spark.StrokeStartLineCap = 'Round'; $spark.StrokeEndLineCap = 'Round'
            $spark.Stroke = Brush $(if ($on) { $acc } else { '#77747F' })
            $pc = New-Object Windows.Media.PointCollection
            for ($pi2 = 0; $pi2 -lt 10; $pi2++) { $pc.Add((New-Object Windows.Point(($pi2 * 6.6), (9 - [double]$pg[$pi2] / 12.0 * 8)))) }
            $spark.Points = $pc; $spark.Width = 62; $spark.Height = 18; $spark.VerticalAlignment = 'Center'; $spark.HorizontalAlignment = 'Right'
            $mid = New-Object Windows.Shapes.Line
            $mid.X1 = 0; $mid.X2 = 60; $mid.Y1 = 9; $mid.Y2 = 9; $mid.Stroke = Brush '#1AFFFFFF'; $mid.StrokeThickness = 1
            $mid.HorizontalAlignment = 'Right'; $mid.VerticalAlignment = 'Center'
            [Windows.Controls.Grid]::SetColumn($mid, 2); [void]$rg.Children.Add($mid)
            [Windows.Controls.Grid]::SetColumn($spark, 2); [void]$rg.Children.Add($spark)
            $row.Content = $rg
            $row.Add_Click({ param($src, $e) Close-BigPresets; Apply-Preset ([string]$src.Tag); Refresh-Big -Force })
            # rows drift in one after another
            $rt = New-Object Windows.Media.TranslateTransform 0, 6; $row.RenderTransform = $rt
            Keys $row $OP @(@(0, 0), @((20 + $ri * 28), 0, 'Linear'), @((200 + $ri * 28), 1, 'Soft'))
            Tween $rt $TY 6 0 260 (20 + $ri * 28) 'Out'
            [void]$BU.BPresetList.Children.Add($row)
            $ri++
        }
    }
}
function Open-BigPresets {
    Build-BigPresets
    # and a way into what everyone else made
    $cr = New-Object Windows.Controls.Button; $cr.Style = $BigEq.FindResource('BRow'); $cr.Margin = New-Object Windows.Thickness(0, 8, 0, 0)
    $ct = New-Object Windows.Controls.TextBlock; $ct.Text = [string][char]0x2726 + '  Browse community presets'; $ct.FontSize = 12.5; $ct.FontWeight = [Windows.FontWeights]::Bold
    $ct.Foreground = New-CommBrush; $cr.Content = $ct
    $cr.Add_Click({ Close-BigPresets; Go-Community })
    [void]$BU.BPresetList.Children.Add($cr)
    $BU.BPresetPopup.IsOpen = $true
    Anim $BU.BPresetChevRot ([Windows.Media.RotateTransform]::AngleProperty) 180 220
}
function Close-BigPresets {
    $BU.BPresetPopup.IsOpen = $false
}
function Big-Note([string]$text) {
    if (-not $BigEq) { return }
    $BU.BStatus.Text = $text
    Keys $BU.BStatus $OP @(@(0, 0), @(220, 1, 'Soft'))
    $bigNoteTimer.Stop(); $bigNoteTimer.Start()
}
$bigNoteTimer = New-Object Windows.Threading.DispatcherTimer
$bigNoteTimer.Interval = [TimeSpan]::FromSeconds(3.5)
$bigNoteTimer.Add_Tick({ $bigNoteTimer.Stop(); if ($BigEq) { Anim $BU.BStatus $OP 0 400 } })

function Update-BigColours([string]$acc) {
    $BEQ.AccSig = $acc
}
function Refresh-Big([switch]$Force) {
    if (-not $BigEq) { return }
    $acc = Acc
    if ($acc -ne $BEQ.AccSig) {
        if ($BEQ.Curve) { Update-BigColours $acc } else { Build-BigGraph }
        $vb2 = New-Object Windows.Media.LinearGradientBrush
        $vb2.StartPoint = New-Object Windows.Point(0, 1); $vb2.EndPoint = New-Object Windows.Point(0, 0)
        $vb2.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#D9D7E2'), 0)))
        $vb2.GradientStops.Add((New-Object Windows.Media.GradientStop((Col $acc), 1)))
        $BU.BVolFill.Background = $vb2
    }
    $sig = ($S.Gains -join ',') + '|' + $S.Preamp + '|' + $S.Enabled + '|' + $S.Bass + '|' + $S.Preset + '|' + $S.Edit + '|' + $UserPresets.Count + '|' + $S.Active
    if ($sig -eq $BEQ.Sig -and -not $Force) { return }
    $prevPick = $(if ($BEQ.Sig) { (($BEQ.Sig -split '\|')[5]) + '/' + (($BEQ.Sig -split '\|')[7]) } else { '' })
    $BEQ.Sig = $sig
    Update-BigGraph; Update-BigVol
    $BU.BPresetName.Text = [string]$S.Preset
    if ($S.Enabled) {
        $BU.BSwitch.Background = $BigEq.FindResource('Chrome'); $BU.BKnob.Fill = Brush '#0C0B10'; $BU.BKnob.Margin = New-Object Windows.Thickness(23, 0, 0, 0)
        $BU.BLive.Text = (Edit-Status)
        $bl = 'live'; if ($S.Edit -ne 'Master') { try { $bl = Get-RouteState $S.Edit } catch {} }
        if ($S.Edit -ne 'Master' -and $bl -in 'off', 'none', 'engine') {
            $BU.BLive.Text = 'Editing ' + (Profile-Label $S.Edit) + '  ' + [char]0x00B7 + '  set up channels to hear it'
            $BU.BLive.Foreground = Brush '#3DDC84'; $BU.BLive.Cursor = [Windows.Input.Cursors]::Hand; $BU.BLive.TextDecorations = [Windows.TextDecorations]::Underline
            $BU.BLive.ToolTip = 'Open Channels: what it does and how to turn it on'
        } else {
            $BU.BLive.Foreground = Brush '#A9A6B4'; $BU.BLive.Cursor = $null; $BU.BLive.TextDecorations = $null
            $BU.BLive.ToolTip = $(if ($S.Edit -eq 'Master') { 'Master runs through Equalizer APO on your speakers' } else { (Profile-Label $S.Edit) + ' has its own EQ, volume and mute' })
        }
        $BU.BDot.Fill = Brush '#7CF2A6'; $BU.BDotGlow.Color = Col '#7CF2A6'
    } else {
        $BU.BSwitch.Background = Brush '#2AFFFFFF'; $BU.BKnob.Fill = Brush '#D9D7E2'; $BU.BKnob.Margin = New-Object Windows.Thickness(3, 0, 0, 0)
        $BU.BLive.Text = 'Off - your audio is untouched'
        $BU.BDot.Fill = Brush '#77747F'; $BU.BDotGlow.Color = Col '#000000'
    }
    if ($Force -or $prevPick -ne ([string]$S.Edit + '/' + [string]$S.Active)) { Build-BigTargets }
}

$bigTimer = New-Object Windows.Threading.DispatcherTimer
$bigTimer.Interval = [TimeSpan]::FromMilliseconds(33)
$bigTimer.Add_Tick({
    if (-not $BigEq) { $bigTimer.Stop(); return }
    try {
        if ((Big-Intro) -lt 1) { Update-BigGraph; Update-BigVol }
        Refresh-Big
    } catch { Big-Fail $_ }
})
# if anything in the full EQ goes wrong, log it and close just that window; the widget keeps running
function Big-Fail($err) {
    $msg = $(if ($err.Exception) { $err.Exception.Message } else { [string]$err })
    $where = $(if ($err.InvocationInfo) { ' (line ' + $err.InvocationInfo.ScriptLineNumber + ')' } else { '' })
    Write-Log 'eq' ('full EQ problem: ' + $msg + $where)
    $bigTimer.Stop()
    if ($BigEq) { try { Finish-CloseEq } catch {} }
    try { Set-EqButtons $true } catch {}
}
$bigCloser = New-Object Windows.Threading.DispatcherTimer
$bigCloser.Interval = [TimeSpan]::FromMilliseconds(240)
$bigCloser.Add_Tick({ $bigCloser.Stop(); if ($BigEq) { try { Finish-CloseEq } catch {} } })

function Close-BigEq([switch]$Instant) {
    if (-not $BigEq -or $bigCloser.IsEnabled) { return }
    if ($Instant) { Finish-CloseEq; return }
    $bigTimer.Stop()
    $w0 = $UI.Shell.ActualWidth
    Keys $UI.Shell ([Windows.FrameworkElement]::WidthProperty) @(@(0, $w0), @(420, $CARD_W, 'InOut'))
    Keys $BigEq $OP @(@(0, $BigEq.Opacity), @(260, 0, 'Soft'))
    $bigCloser.Interval = [TimeSpan]::FromMilliseconds(430)
    $bigCloser.Start()
}
function Finish-CloseEq {
    $bigCloser.Stop(); $bigTimer.Stop()
    $k0 = [double]$S.Scale
    $side = $EqOpen
    $UI.WingHost.Children.Clear()
    $script:BigEq = $null; $BEQ.Curve = $null; $script:EqOpen = ''
    Snap $UI.Shell ([Windows.FrameworkElement]::WidthProperty) $CARD_W
    Set-WingLayout ''
    if ($side -eq 'Left') { $window.Left = $window.Left + $BIG_CW * $k0 }
    $window.Width = $WIN_W * $k0
    Set-EqButtons $true
    if ($null -ne $BEQ.HomeL) { $window.Left = $BEQ.HomeL; $BEQ.HomeL = $null }
    Queue-Save
    $leaveTimer.Stop(); $leaveTimer.Start()
}

$BIG_CW = 884; $BIG_CH = $CARD_H
# a rounded rectangle where each corner can have its own radius (the seam side gets square corners)
function New-RoundGeo([double]$w, [double]$h, [double]$tl, [double]$tr, [double]$br, [double]$bl) {
    $geo = New-Object Windows.Media.StreamGeometry
    $ctx = $geo.Open()
    $ctx.BeginFigure((New-Object Windows.Point($tl, 0)), $true, $true)
    $ctx.LineTo((New-Object Windows.Point(($w - $tr), 0)), $true, $false)
    if ($tr -gt 0) { $ctx.ArcTo((New-Object Windows.Point($w, $tr)), (New-Object Windows.Size($tr, $tr)), 0, $false, 'Clockwise', $true, $false) }
    $ctx.LineTo((New-Object Windows.Point($w, ($h - $br))), $true, $false)
    if ($br -gt 0) { $ctx.ArcTo((New-Object Windows.Point(($w - $br), $h)), (New-Object Windows.Size($br, $br)), 0, $false, 'Clockwise', $true, $false) }
    $ctx.LineTo((New-Object Windows.Point($bl, $h)), $true, $false)
    if ($bl -gt 0) { $ctx.ArcTo((New-Object Windows.Point(0, ($h - $bl))), (New-Object Windows.Size($bl, $bl)), 0, $false, 'Clockwise', $true, $false) }
    $ctx.LineTo((New-Object Windows.Point(0, $tl)), $true, $false)
    if ($tl -gt 0) { $ctx.ArcTo((New-Object Windows.Point($tl, 0)), (New-Object Windows.Size($tl, $tl)), 0, $false, 'Clockwise', $true, $false) }
    $ctx.Close(); $geo.Freeze()
    return $geo
}
# the card's corners: square on the side the EQ is joined to ('' = all round)
$ShellJoin = ''
function Update-ShellClip {
    $sw = $UI.Shell.ActualWidth; $sh = $UI.Shell.ActualHeight
    if ($sw -le 0 -or $sh -le 0) { return }
    $l = $(if ($ShellJoin -eq 'Left') { 0 } else { 19 }); $r = $(if ($ShellJoin -eq 'Right') { 0 } else { 19 })
    $UI.ShellClip.Clip = New-RoundGeo $sw $sh $l $r $r $l
}
# put the panel right against the card: on the left if there's room, otherwise on the right
function Get-WidgetArea { return (Get-AreaAt ($window.Left + $window.ActualWidth / 2) ($window.Top + $window.ActualHeight / 2)) }
# the usable area (no taskbar) of the display under a point, in WPF units
function Get-AreaAt([double]$ax, [double]$ay) {
    try {
        $src0 = [Windows.PresentationSource]::FromVisual($window)
        if (-not $src0 -and $OrbWin) { $src0 = [Windows.PresentationSource]::FromVisual($OrbWin) }
        $px0 = $(if ($src0) { $src0.CompositionTarget.TransformFromDevice.M11 } else { 1.0 })
        $cx0 = [int]($ax / $px0); $cy0 = [int]($ay / $px0)
        $wa0 = [System.Windows.Forms.Screen]::FromPoint((New-Object System.Drawing.Point($cx0, $cy0))).WorkingArea
        return (New-Object Windows.Rect(($wa0.Left * $px0), ($wa0.Top * $px0), ($wa0.Width * $px0), ($wa0.Height * $px0)))
    } catch { return [Windows.SystemParameters]::WorkArea }
}
# which side to open on: wherever there's more room, away from the nearest edge of the screen
function Pick-BigSide {
    $k0 = [double]$S.Scale
    $wa0 = Get-WidgetArea
    if ($S.EqSide -eq 'left') { return 'Left' }
    if ($S.EqSide -eq 'right') { return 'Right' }
    $edgeL = $window.Left + 26 * $k0; $edgeR = $edgeL + $CARD_W * $k0
    $roomL = $edgeL - $wa0.Left; $roomR = $wa0.Right - $edgeR
    return $(if ($roomL -ge $roomR) { 'Left' } else { 'Right' })
}
function Set-EqButtons([bool]$show) {
    $vis = $(if ($show) { 'Visible' } else { 'Collapsed' })
    $UI.EqBtn.Visibility = $vis; $UI.EqExpandBtn.Visibility = $vis
}
$window.Add_IsVisibleChanged({ if (-not $window.IsVisible -and $BigEq) { try { Close-BigEq -Instant } catch {} } })
# The full EQ is part of the widget's own panel: the panel grows sideways and the EQ slides out from behind the card.
# One panel, one background, one border and one set of rounded corners, so there's nothing to line up.
$EqOpen = ''
$WIN_W = 372
function Set-WingLayout([string]$side) {
    $k0 = [double]$S.Scale
    $sm = $UI.Shell.Margin
    if ($side -eq 'Left') {
        # the window grows to the left (into empty, see-through space); the card stays exactly where it is
        $UI.Shell.HorizontalAlignment = 'Right'; $UI.Shell.Margin = New-Object Windows.Thickness(0, $sm.Top, ($WIN_W - 26 - $CARD_W), $sm.Bottom)
        foreach ($lay in $UI.CardLayer, $UI.PillLayer) { $lay.HorizontalAlignment = 'Right' }
        $UI.WingHost.HorizontalAlignment = 'Left'
    } else {
        $UI.Shell.HorizontalAlignment = 'Left'; $UI.Shell.Margin = New-Object Windows.Thickness(26, $sm.Top, 0, $sm.Bottom)
        foreach ($lay in $UI.CardLayer, $UI.PillLayer) { $lay.HorizontalAlignment = 'Left' }
        $UI.WingHost.HorizontalAlignment = $(if ($side -eq 'Right') { 'Right' } else { 'Left' })
    }
}
function Open-BigEq {
    if ($BigEq) { return }
    try { $wg = [Windows.Markup.XamlReader]::Parse($bigEqXaml) }
    catch { Write-Log 'eq' ('full EQ failed: ' + $_.Exception.Message); return }
    $script:BigEq = $wg
    $script:BU = @{}
    foreach ($bn in 'BHeader','BDot','BDotGlow','BLive','BClose','BSwitch','BKnob',
                    'BRow1','BTargets','BMixer','BVolPanel','BVolTrack','BVolFill','BVolThumb','BVolGlow','BVolText','BVolDb','BGraphPanel','BGraph','BToolRow','BTools',
                    'BChanList','BChanPanel','BPresetBtn','BPresetName','BPresetChevRot','BNameBox','BNameHint','BSave','BDelete','BReset','BExport','BImport','BCommunity','BPresetPopup','BPresetList',
                    'BStatus') { $BU[$bn] = $wg.FindName($bn) }
    $BEQ.Sig = ''; $BEQ.AccSig = ''; $BEQ.Drag = -1; $BEQ.Hover = -1; $BEQ.Curve = $null
    # the card opens fully on the player first
    if (-not $S.Expanded) { Expand-Now } else { Snap $UI.Shell ([Windows.FrameworkElement]::HeightProperty) $CARD_H; Snap $UI.Shell ([Windows.FrameworkElement]::WidthProperty) $CARD_W }
    if ($S.View -ne 'Player') { Show-View 'Player' -Instant }
    Set-EqButtons $false
    $k0 = [double]$S.Scale
    $BEQ.Side = Pick-BigSide
    $BEQ.HomeL = $null
    # if even the roomier side is too tight, slide the widget over just enough (it slides back when the EQ closes)
    $waB = Get-WidgetArea
    $eqW = $BIG_CW * $k0
    $cardL0 = $window.Left + 26 * $k0; $cardR0 = $cardL0 + $CARD_W * $k0
    $shift = 0.0
    if ($BEQ.Side -eq 'Left' -and ($cardL0 - $eqW) -lt $waB.Left) { $shift = $waB.Left - ($cardL0 - $eqW) }
    if ($BEQ.Side -eq 'Right' -and ($cardR0 + $eqW) -gt $waB.Right) { $shift = $waB.Right - ($cardR0 + $eqW) }
    if ([Math]::Abs($shift) -gt 0.5) { $BEQ.HomeL = $window.Left; $window.Left = $window.Left + $shift }
    # make room in the window, keep the card still, and put the EQ in the panel behind it
    $script:EqOpen = $BEQ.Side
    Set-WingLayout $BEQ.Side
    if ($BEQ.Side -eq 'Left') { $window.Left = $window.Left - $eqW }
    $window.Width = ($WIN_W + $BIG_CW) * $k0
    $UI.WingHost.Children.Clear(); [void]$UI.WingHost.Children.Add($wg)
    $BU.BClose.Content = [string][char]$(if ($BEQ.Side -eq 'Left') { 0xE76C } else { 0xE76B })
    $BU.BClose.Add_Click({ try { Close-BigEq } catch { Big-Fail $_; try { Close-BigEq -Instant } catch {} } })

    # graph: drag a point, double-click resets it, scroll a point for 0.5 dB steps, scroll elsewhere for boost
    $BU.BGraph.Add_MouseLeftButtonDown({ param($src, $e)
        $gp = $e.GetPosition($BU.BGraph); $gi = BNear $gp.X
        if ($e.ClickCount -ge 2) { Big-SetGain $gi 0; $e.Handled = $true; return }
        $BEQ.Drag = $gi; [void]$BU.BGraph.CaptureMouse(); Big-Hover $gi; Big-SetGain $gi (BGain $gp.Y); Big-Tip $gi
        $e.Handled = $true })
    $BU.BGraph.Add_MouseMove({ param($src, $e)
        $gp = $e.GetPosition($BU.BGraph)
        if ($BEQ.Drag -ge 0) { Big-SetGain $BEQ.Drag (BGain $gp.Y); return }
        $gi = BNear $gp.X
        if ([Math]::Abs((BX $Freqs[$gi]) - $gp.X) -lt 20) { Big-Hover $gi; Big-Tip $gi } else { Big-Hover -1; Big-HideTip } })
    $BU.BGraph.Add_MouseLeftButtonUp({ param($src, $e) $BEQ.Drag = -1; $BU.BGraph.ReleaseMouseCapture(); $e.Handled = $true })
    $BU.BGraph.Add_MouseLeave({ if ($BEQ.Drag -lt 0) { Big-Hover -1; Big-HideTip } })
    $BU.BGraph.Add_SizeChanged({ try { Build-BigGraph } catch { Big-Fail $_ } })
    $wg.Add_PreviewMouseWheel({ param($src, $e)
        if ($BU.BPresetPopup.IsOpen) { return }
        if ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) { return }   # Ctrl + scroll = resize, handled by the widget
        $step = 0.5 * [Math]::Sign($e.Delta)
        if ($BU.BGraph.IsMouseOver -and $BEQ.Hover -ge 0) { Big-SetGain $BEQ.Hover ($S.Gains[$BEQ.Hover] + $step); Big-Tip $BEQ.Hover }
        else { return }
        $e.Handled = $true })
    # boost slider
    $BU.BVolTrack.Add_MouseLeftButtonDown({ param($src, $e) $BEQ.VolDrag = $true; [void]$BU.BVolTrack.CaptureMouse(); Big-VolFromY ($e.GetPosition($BU.BVolTrack).Y); $e.Handled = $true })
    $BU.BVolTrack.Add_MouseMove({ param($src, $e) if ($BEQ.VolDrag) { Big-VolFromY ($e.GetPosition($BU.BVolTrack).Y) } })
    $BU.BVolTrack.Add_MouseLeftButtonUp({ param($src, $e) $BEQ.VolDrag = $false; $BU.BVolTrack.ReleaseMouseCapture(); $e.Handled = $true })
    $BU.BVolTrack.Add_SizeChanged({ try { Update-BigVol } catch { Big-Fail $_ } })
    # presets and tools
    try { Set-CommLook $BU.BCommunity } catch {}
    $BU.BCommunity.Add_Click({ Go-Community })
    $BU.BLive.Add_MouseLeftButtonDown({ param($src, $e) if ($S.Edit -ne 'Master' -and $src.Cursor) { $e.Handled = $true; Show-View 'AppEq' } })
    $BU.BPresetBtn.Add_Click({ if ($BU.BPresetPopup.IsOpen) { Close-BigPresets } else { Open-BigPresets } })
    $BU.BPresetPopup.Add_Closed({ Anim $BU.BPresetChevRot ([Windows.Media.RotateTransform]::AngleProperty) 0 220 })
    $BU.BNameBox.Add_TextChanged({ $BU.BNameHint.Visibility = $(if ($BU.BNameBox.Text) { 'Collapsed' } else { 'Visible' }) })
    $BU.BNameBox.Add_KeyDown({ param($src, $e) if ($e.Key -eq 'Return') { $BU.BSave.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); $e.Handled = $true } })
    $BU.BSave.Add_Click({
        $pn = $BU.BNameBox.Text.Trim()
        if (-not $pn) { Big-Note 'Type a name for the preset first'; [void]$BU.BNameBox.Focus(); return }
        if ($BuiltIn.Contains($pn) -or $pn -eq 'Custom') { Big-Note 'That name is taken by a built-in preset'; return }
        $UserPresets[$pn] = @{ Gains = [double[]]$S.Gains.Clone(); Bass = $S.Bass }
        Save-Presets; $S.Preset = $pn; Build-Chips; Queue-Save
        $BU.BNameBox.Text = ''; Big-Note ('Saved "' + $pn + '"'); Refresh-Big -Force })
    $BU.BDelete.Add_Click({
        # click once to arm, again within a few seconds to delete (no pop-up that could hide behind the window)
        $pn = [string]$S.Preset
        if (-not $UserPresets.Contains($pn)) { Big-Note 'Only your own presets can be deleted'; return }
        if ($BEQ.DelArm -ne $pn -or ([DateTime]::Now - $BEQ.DelAt).TotalSeconds -gt 3.5) {
            $BEQ.DelArm = $pn; $BEQ.DelAt = [DateTime]::Now; Big-Note ('Click Delete again to remove "' + $pn + '"'); return }
        $BEQ.DelArm = ''
        $UserPresets.Remove($pn); Save-Presets
        $S.Preset = 'Custom'; Build-Chips; Queue-Save
        Big-Note ('Deleted "' + $pn + '"'); Refresh-Big -Force })
    $BU.BReset.ToolTip = 'Reset this channel only: EQ, preset, boost, volume and mute'
    $BU.BReset.Add_Click({
        Reset-Channel ([string]$S.Edit)
        Big-Note ((Profile-Label $S.Edit) + ' is back to default'); Refresh-Big -Force })
    $BU.BExport.Add_Click({
        $dlg = New-Object Microsoft.Win32.SaveFileDialog
        $dlg.Filter = 'Unmusique EQ (*.json)|*.json'; $dlg.FileName = $(if ($S.Preset -and $S.Preset -ne 'Custom') { [string]$S.Preset } else { 'My EQ' }) + '.json'
        if ($dlg.ShowDialog($window)) {
            try {
                @{ Name = [IO.Path]::GetFileNameWithoutExtension($dlg.FileName); Gains = $S.Gains; Bass = $S.Bass; Preamp = $S.Preamp } |
                    ConvertTo-Json -Depth 3 | Set-Content -Path $dlg.FileName -Encoding UTF8
                Big-Note ('Exported to ' + [IO.Path]::GetFileName($dlg.FileName))
            } catch { Big-Note "Couldn't save that file" }
        } })
    $BU.BImport.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Filter = 'Unmusique or Thornveil EQ (*.json)|*.json|All files|*.*'
        if ($dlg.ShowDialog($window)) {
            try {
                $jo = Get-Content -Path $dlg.FileName -Raw | ConvertFrom-Json
                $ig = @($jo.Gains | ForEach-Object { [double]$_ })
                if ($ig.Count -ne 10) { throw 'bad file' }
                $pn = $(if ($jo.Name) { [string]$jo.Name } else { [IO.Path]::GetFileNameWithoutExtension($dlg.FileName) })
                if ($BuiltIn.Contains($pn) -or $pn -eq 'Custom') { $pn = $pn + ' (imported)' }
                $UserPresets[$pn] = @{ Gains = [double[]]$ig; Bass = [bool]$jo.Bass }
                Save-Presets
                if ($null -ne $jo.Preamp) { $S.Preamp = [Math]::Min($PRE_TOP, [Math]::Max($PRE_MIN, [double]$jo.Preamp)); Update-Preamp }
                Apply-Preset $pn
                Big-Note ('Imported "' + $pn + '"'); Refresh-Big -Force
            } catch { Big-Note "That file isn't an EQ preset" }
        } })
    $BU.BSwitch.Add_MouseLeftButtonDown({ param($src, $e) $S.Enabled = -not $S.Enabled; Update-EqSwitch; Update-TrayItems; Queue-Save; Refresh-Big -Force; $e.Handled = $true })

    # opening: the panel widens in one smooth motion and the EQ slides out from behind the card,
    # then its rows settle in, the curve rises from flat and the points pop in
    $wg.Add_Loaded({ try {
        $BEQ.IntroAt = [DateTime]::Now.AddMilliseconds(220)
        Refresh-Big -Force
        Keys $UI.Shell ([Windows.FrameworkElement]::WidthProperty) @(@(0, $CARD_W), @(560, ($CARD_W + $BIG_CW), 'Out'))
        Keys $BigEq $OP @(@(0, 0), @(120, 0, 'Linear'), @(460, 1, 'Soft'))
        $ri = 0
        foreach ($row in $BU.BHeader, $BU.BMixer, $BU.BToolRow) {
            $rt = New-Object Windows.Media.TranslateTransform 0, 12; $row.RenderTransform = $rt
            Keys $row $OP @(@(0, 0), @((180 + $ri * 60), 0, 'Linear'), @((460 + $ri * 60), 1, 'Soft'))
            Tween $rt $TY 12 0 480 (180 + $ri * 60) 'Out'
            $ri++
        }
        $ni = 0
        foreach ($nsc in $BEQ.Scales) {
            Keys $nsc ([Windows.Media.ScaleTransform]::ScaleXProperty) @(@(0, 0), @((320 + $ni * 35), 0, 'Linear'), @((620 + $ni * 35), 1, 'Back'))
            Keys $nsc ([Windows.Media.ScaleTransform]::ScaleYProperty) @(@(0, 0), @((320 + $ni * 35), 0, 'Linear'), @((620 + $ni * 35), 1, 'Back'))
            $ni++
        }
        $bigTimer.Start()
    } catch { Big-Fail $_ } })
}

$UI.EqExpandBtn.Add_Click({ try { if ($BigEq) { Close-BigEq } else { Open-BigEq } } catch { Big-Fail $_ } })

# ------------------------------------------------------------------ accent colour (any colour you like)
$AccentList = @('#D2354C', '#FF8FC0', '#F2B35B', '#9BE36A', '#5ED6C8', '#8FB8FF', '#A98BFF', '#E6E6EE')

function Refresh-Accent {
    Update-ModeButtons; Update-LyricsBtn; Draw-VolColour; Update-Seg
    if ($S.View -eq 'Eq') { Build-Chips }
    Build-Swatches
}

function Set-Accent([string]$hex, [string]$mode = 'Fixed') {
    if ($hex) { $S.Accent = $hex }
    $S.AccentMode = $mode
    Refresh-Accent; Queue-Save
}

function Build-Swatches {
    $UI.AccentSwatches.Children.Clear()
    foreach ($hex in $AccentList) {
        $sw = New-Object Windows.Shapes.Ellipse
        $sw.Width = 26; $sw.Height = 26; $sw.Margin = New-Object Windows.Thickness(0, 0, 8, 8)
        $sw.Fill = Brush $hex; $sw.Cursor = [Windows.Input.Cursors]::Hand; $sw.Tag = $hex
        $on = ($S.AccentMode -eq 'Fixed' -and $S.Accent -eq $hex)
        $sw.Stroke = Brush $(if ($on) { '#FFFFFF' } else { '#30FFFFFF' })
        $sw.StrokeThickness = $(if ($on) { 2.5 } else { 1 })
        $sw.Add_MouseLeftButtonDown({ param($src, $e) Set-Accent ([string]$src.Tag) 'Fixed'; $e.Handled = $true })
        [void]$UI.AccentSwatches.Children.Add($sw)
    }
    $UI.AlbumAccentBtn.Background = $(if ($S.AccentMode -eq 'Album') { $window.FindResource('Chrome') } else { Brush '#1FFFFFFF' })
    $UI.AlbumAccentBtn.Foreground = Brush $(if ($S.AccentMode -eq 'Album') { '#0C0B10' } else { '#E4E4EC' })
}

function Pick-CustomAccent {
    Add-Type -AssemblyName System.Windows.Forms
    $UI.AccentPopup.IsOpen = $false
    $dlg = New-Object System.Windows.Forms.ColorDialog
    $dlg.FullOpen = $true; $dlg.AnyColor = $true
    $cur = Col $S.Accent
    $dlg.Color = [System.Drawing.Color]::FromArgb($cur.R, $cur.G, $cur.B)
    $owner = New-Object System.Windows.Forms.NativeWindow
    try {
        $owner.AssignHandle((New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle)
        if ($dlg.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
            Set-Accent ('#{0:X2}{1:X2}{2:X2}' -f $dlg.Color.R, $dlg.Color.G, $dlg.Color.B) 'Fixed'
        }
    } finally { try { $owner.ReleaseHandle() } catch {} }
}

function Pick-CustomBg {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.ColorDialog
    $dlg.FullOpen = $true; $dlg.AnyColor = $true
    $cur = Col ([string]$S.BgColor)
    $dlg.Color = [System.Drawing.Color]::FromArgb($cur.R, $cur.G, $cur.B)
    $owner = New-Object System.Windows.Forms.NativeWindow
    try {
        $owner.AssignHandle((New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle)
        if ($dlg.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
            $S.BgColor = '#{0:X2}{1:X2}{2:X2}' -f $dlg.Color.R, $dlg.Color.G, $dlg.Color.B
            if ([string]$S.BgStyle -notin 'glass', 'color') { $S.BgStyle = 'color' }
            Apply-BgStyle; Queue-Save
        }
    } finally { try { $owner.ReleaseHandle() } catch {} }
}
$UI.PaletteBtn.Add_Click({ Build-Swatches; $UI.AccentPopup.IsOpen = -not $UI.AccentPopup.IsOpen })
$UI.AlbumAccentBtn.Add_Click({ if ($S.AccentMode -eq 'Album') { Set-Accent $null 'Fixed' } else { Set-Accent $null 'Album' } })
$UI.CustomAccentBtn.Add_Click({ Pick-CustomAccent })
# keep the widget open while the colour picker is in use
$UI.AccentPopup.Add_Opened({ $leaveTimer.Stop() })

# ------------------------------------------------------------------ smooth sliders
# Every slider eases toward its value on each screen refresh, so clicks, drags, scrolling
# and normal playback all glide instead of jumping.
$Sl = @{
    Seek = @{ Tgt = 0.0; Disp = 0.0; Fast = $false; Track = $UI.SeekTrack; Fill = $UI.SeekFill; Thumb = $UI.SeekThumb; Half = 6.5 }
    Vol  = @{ Tgt = 0.5; Disp = 0.5; Fast = $false; Track = $UI.VolTrack;  Fill = $UI.VolFill;  Thumb = $UI.VolThumb;  Half = 6.5 }
    Pre  = @{ Tgt = 0.0; Disp = 0.0; Fast = $false; Track = $UI.PreTrack;  Fill = $UI.PreFill;  Thumb = $UI.PreThumb;  Half = 8.0 }
}
$Sl.Vol.Tgt = [double]$M.Vol; $Sl.Vol.Disp = $Sl.Vol.Tgt
$Sl.Pre.Tgt = Pre-Frac ([double]$S.Preamp); $Sl.Pre.Disp = $Sl.Pre.Tgt
$Smooth = @{ Last = [DateTime]::Now }

function Draw-Slider($d) {
    $w = [double]$d.Track.ActualWidth
    if ($w -le 0) { return }
    # the knob travels between its own radius at each end, so it never pokes out of the bar
    $f = [Math]::Min([double]1.0, [Math]::Max([double]0.0, [double]$d.Disp))
    $x = $d.Half + ($w - 2 * $d.Half) * $f
    $d.Fill.Width = $w * $f                       # the fill shows the true amount: empty at 0, full at 100%
    $d.Thumb.Margin = New-Object Windows.Thickness(($x - $d.Half), 0, 0, 0)
}

# (a handler on every screen refresh keeps WPF redrawing 60 times a second, so it's only attached while needed)
$SmoothOn = $false
$smoothTick = [EventHandler]{
    $now = [DateTime]::Now
    $dt = [Math]::Min(0.05, ($now - $Smooth.Last).TotalSeconds)
    $Smooth.Last = $now
    $moving = $false
    if (-not $window.IsVisible -or -not $S.Expanded) { foreach ($d in $Sl.Values) { $d.Disp = [double]$d.Tgt }; Stop-Smooth; return }
    foreach ($d in $Sl.Values) {
        $gap = [double]$d.Tgt - [double]$d.Disp
        if ([Math]::Abs($gap) -lt 0.0004) {
            if ($d.Disp -ne $d.Tgt) { $d.Disp = [double]$d.Tgt; Draw-Slider $d }
            continue
        }
        $moving = $true
        # critically-damped style easing: quick when dragging, softer for jumps
        $rate = if ($d.Fast) { 38.0 } else { 14.0 }
        $d.Disp = [double]$d.Disp + $gap * (1.0 - [Math]::Exp(-$rate * $dt))
        Draw-Slider $d
    }
    if (-not $moving) { Stop-Smooth }
}
function Start-Smooth { if (-not $SmoothOn) { $script:SmoothOn = $true; $Smooth.Last = [DateTime]::Now; [Windows.Media.CompositionTarget]::add_Rendering($smoothTick) } }
function Stop-Smooth { if ($SmoothOn) { $script:SmoothOn = $false; [Windows.Media.CompositionTarget]::remove_Rendering($smoothTick) } }
# a light check, 8 times a second: any slider with somewhere to go starts the easing
$smoothWatch = New-Object Windows.Threading.DispatcherTimer
$smoothWatch.Interval = [TimeSpan]::FromMilliseconds(40)
$smoothWatch.Add_Tick({ if ($SmoothOn -or -not $S.Expanded -or -not $window.IsVisible) { return }; foreach ($d in $Sl.Values) { if ([Math]::Abs([double]$d.Tgt - [double]$d.Disp) -ge 0.0004) { Start-Smooth; return } } })
$smoothWatch.Start()

# hovering a slider: the bar thickens a little and its knob fades in and grows
function Hover-Slider($bg, $fill, $thumb, $scale, [double]$thin, [double]$thick, [bool]$on, [bool]$alwaysThumb) {
    Anim $bg ([Windows.FrameworkElement]::HeightProperty) $(if ($on) { $thick } else { $thin }) 200
    Anim $fill ([Windows.FrameworkElement]::HeightProperty) $(if ($on) { $thick } else { $thin }) 200
    if (-not $alwaysThumb) { Anim $thumb $OP $(if ($on) { 1 } else { 0 }) 180 }
    Anim $scale ([Windows.Media.ScaleTransform]::ScaleXProperty) $(if ($on) { 1.15 } else { $(if ($alwaysThumb) { 1.0 } else { 0.6 }) }) 220
    Anim $scale ([Windows.Media.ScaleTransform]::ScaleYProperty) $(if ($on) { 1.15 } else { $(if ($alwaysThumb) { 1.0 } else { 0.6 }) }) 220
}
$UI.SeekTrack.Add_MouseEnter({ Hover-Slider $UI.SeekBg $UI.SeekFill $UI.SeekThumb $UI.SeekThumbScale 4 6 $true $false })
$UI.SeekTrack.Add_MouseLeave({ if (-not $M.SeekDrag) { Hover-Slider $UI.SeekBg $UI.SeekFill $UI.SeekThumb $UI.SeekThumbScale 4 6 $false $false } })
$UI.VolTrack.Add_MouseEnter({ Hover-Slider $UI.VolBg $UI.VolFill $UI.VolThumb $UI.VolThumbScale 5 7 $true $false })
$UI.VolTrack.Add_MouseLeave({ if (-not $M.VolDrag) { Hover-Slider $UI.VolBg $UI.VolFill $UI.VolThumb $UI.VolThumbScale 5 7 $false $false } })
$UI.PreTrack.Add_MouseEnter({ Hover-Slider $UI.PreBg $UI.PreFill $UI.PreThumb $UI.PreThumbScale 4 6 $true $true })
$UI.PreTrack.Add_MouseLeave({ if (-not $M.PreDrag) { Hover-Slider $UI.PreBg $UI.PreFill $UI.PreThumb $UI.PreThumbScale 4 6 $false $true } })
# scroll the wheel over the preamp for half-dB steps

# ------------------------------------------------------------------ timers
$mediaTimer = New-Object Windows.Threading.DispatcherTimer
$mediaTimer.Interval = [TimeSpan]::FromMilliseconds(800)
$mediaTimer.Add_Tick({ if ($window.IsVisible -or $MiniOn) { Poll-Media } })

$LastActive = [DateTime]::Now
$frameTimer = New-Object Windows.Threading.DispatcherTimer
$frameTimer.Interval = [TimeSpan]::FromMilliseconds(33)
$frameTimer.Add_Tick({
    # full speed while playing and for a few seconds after (bars and lyrics settle smoothly), then calm
    if ($M.Playing -or $M.SeekDrag) { $script:LastActive = [DateTime]::Now }
    $want0 = $(if (([DateTime]::Now - $LastActive).TotalSeconds -lt 4) { 33 } else { 250 })
    if ($frameTimer.Interval.TotalMilliseconds -ne $want0) { $frameTimer.Interval = [TimeSpan]::FromMilliseconds($want0) }
    if (-not $window.IsVisible) { if ($VizFast) { [UmViz]::ShowCard = $false; [UmViz]::ShowPill = $false }; if ($MiniOn) { Tick-Lyrics }; return }
    if ($VizFast) {
        [UmViz]::Playing = [bool]$M.Playing
        # with channels, the level comes from Unmusique's audio engine (your real speakers)
        [UmViz]::ExtPeak = $(if ($MeterDev -and $RouteOk -and $M.Playing) { [float][UmRoute]::OutputPeak($MeterDev) } else { [float]-1 })
        [UmViz]::ShowCard = [bool]($S.Viz -and $S.Expanded -and $S.View -eq 'Player')
        [UmViz]::ShowPill = [bool]($S.Viz -and -not $S.Expanded)
    } elseif ($S.Viz) { Tick-Viz }
    if ($S.Expanded) { Update-Seek }
    Tick-Lyrics
})

$volTimer = New-Object Windows.Threading.DispatcherTimer
$volTimer.Interval = [TimeSpan]::FromSeconds(3)
$volTimer.Add_Tick({ if ($S.Expanded -and -not $M.VolDrag) { Refresh-Volume } })

# ------------------------------------------------------------------ window, taskbar identity, tray
function Apply-NativeIcon([switch]$Identity) {
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        $icoFile = Join-Path $AppDir 'Unmusique.ico'
        if ($hwnd -ne [IntPtr]::Zero -and (Test-Path $icoFile)) {
            [UmShell]::ApplyIcon($hwnd, $icoFile)
            if ($Identity -and -not $InExe) {
                $relaunch = if (Test-Path $ExePath) { '"' + $ExePath + '"' } else { '"' + (Join-Path $env:WINDIR 'System32\wscript.exe') + '" "' + (Join-Path $AppDir 'Unmusique.vbs') + '"' }
                [UmShell]::ApplyTaskbarIdentity($hwnd, 'x4rp.Unmusique', 'Unmusique', ($icoFile + ',0'), $relaunch)
            }
        }
    } catch {}
}
$window.Add_SourceInitialized({ Apply-NativeIcon -Identity; try { Apply-BgStyle } catch {} })

# place the widget: where it was last time, or near the top-right of the screen
$wa = [Windows.SystemParameters]::WorkArea
$vsL = [Windows.SystemParameters]::VirtualScreenLeft; $vsTop = [Windows.SystemParameters]::VirtualScreenTop
$vsR = $vsL + [Windows.SystemParameters]::VirtualScreenWidth; $vsB = $vsTop + [Windows.SystemParameters]::VirtualScreenHeight
# anywhere on any display counts (it used to accept only the main display)
$onAny = ($null -ne $S.Left -and $S.Left -ge $vsL - 300 -and $S.Left -le $vsR - 60 -and $S.Top -ge $vsTop - 20 -and $S.Top -le $vsB - 80)
if ($onAny) {
    $window.Left = $S.Left; $window.Top = $S.Top
} else {
    $window.Left = $wa.Right - $window.Width + 4; $window.Top = $wa.Top + 60
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$Tray = @{ Icon = $null; Boost = $null; Lyrics = $null; Startup = $null }
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

function Test-Startup { try { return [bool](Get-ItemProperty -Path $RunKey -Name 'Unmusique' -ErrorAction Stop).Unmusique } catch { return $false } }
function Update-TrayItems {
    if ($Tray.Boost) { $Tray.Boost.Checked = [bool]$S.Enabled }
    if ($Tray.Lyrics) { $Tray.Lyrics.Checked = [bool]$S.Lyrics }
    if ($Tray.Startup) { $Tray.Startup.Checked = (Test-Startup) }
}
function Show-Widget { if ($MiniOn) { Restore-FromLogo; return }; $window.Show(); [void]$window.Activate() }
$oneTimer = New-Object Windows.Threading.DispatcherTimer
$oneTimer.Interval = [TimeSpan]::FromMilliseconds(350)
$oneTimer.Add_Tick({ try { if ($OneShow.WaitOne(0)) { Show-Widget; if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' } } } catch {} })
$oneTimer.Start()

try {
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $icoPath = Join-Path $AppDir 'Unmusique.ico'
    if (Test-Path $icoPath) { $ni.Icon = New-Object System.Drawing.Icon($icoPath, [System.Windows.Forms.SystemInformation]::SmallIconSize) }
    else { $ni.Icon = [System.Drawing.SystemIcons]::Application }
    $ni.Text = 'Unmusique'
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $menu.BackColor = [System.Drawing.Color]::FromArgb(22, 22, 26)
    $menu.ForeColor = [System.Drawing.Color]::FromArgb(236, 236, 242)
    $menu.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $miShow = $menu.Items.Add('Show widget')
    $miShow.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $miHide = $menu.Items.Add('Hide widget')
    $miMini = $menu.Items.Add('Minimize to logo / restore')
    $miBigEq = $menu.Items.Add('Open full EQ')
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $Tray.Boost = $menu.Items.Add('Boost and EQ on')
    $Tray.Lyrics = $menu.Items.Add('Show lyrics')
    $miAccent = New-Object System.Windows.Forms.ToolStripMenuItem('Accent colour')
    foreach ($k in $Accents.Keys) {
        $it = $miAccent.DropDownItems.Add($k)
        $it.Tag = $Accents[$k]
        $it.Add_Click({ param($src, $e) Set-Accent ([string]$src.Tag) 'Fixed' })
    }
    [void]$miAccent.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miAlbum = $miAccent.DropDownItems.Add('Match album art')
    $miAlbum.Add_Click({ Set-Accent $null 'Album' })
    $miCustom = $miAccent.DropDownItems.Add('Custom colour...')
    $miCustom.Add_Click({ Show-Widget; Pick-CustomAccent })
    [void]$menu.Items.Add($miAccent)
    $Tray.Startup = $menu.Items.Add('Start with Windows')
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miExit = $menu.Items.Add('Exit')
    $ni.ContextMenuStrip = $menu

    $miShow.Add_Click({ Show-Widget })
    $miHide.Add_Click({ if ($MiniOn) { $OrbWin.Hide() } else { $window.Hide() } })
    $miBigEq.Add_Click({ try { Open-BigEq } catch { Big-Fail $_ } })
    $miMini.Add_Click({ if ($MiniOn) { Restore-FromLogo } else { Minimize-ToLogo } })
    $Tray.Boost.Add_Click({ $S.Enabled = -not $S.Enabled; Update-EqSwitch; Update-TrayItems; Queue-Save })
    $Tray.Lyrics.Add_Click({ $S.Lyrics = -not $S.Lyrics; Update-LyricsBtn; if (-not $S.Lyrics) { Set-LyricText '' } else { $Ly.Current = -2 }; Update-TrayItems; Queue-Save })
    $Tray.Startup.Add_Click({
        if (Test-Startup) { Remove-ItemProperty -Path $RunKey -Name 'Unmusique' -ErrorAction SilentlyContinue }
        else {
            $cmd = if (Test-Path $ExePath) { '"' + $ExePath + '"' } else { '"' + (Join-Path $env:WINDIR 'System32\wscript.exe') + '" "' + (Join-Path $AppDir 'Unmusique.vbs') + '"' }
            New-ItemProperty -Path $RunKey -Name 'Unmusique' -Value $cmd -PropertyType String -Force | Out-Null
        }
        Update-TrayItems })
    $miExit.Add_Click({ $window.Close() })
    $ni.Add_MouseDoubleClick({ if ($window.IsVisible -or ($MiniOn -and $OrbWin.IsVisible)) { if ($MiniOn) { $OrbWin.Hide() } else { $window.Hide() } } else { Show-Widget } })
    $ni.Visible = $true
    $Tray.Icon = $ni
    Update-TrayItems
} catch {}

function Draw-VolColour {
    $vb = New-Object Windows.Media.LinearGradientBrush
    $vb.StartPoint = New-Object Windows.Point(0, 0); $vb.EndPoint = New-Object Windows.Point(1, 0)
    $vb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col '#D9D7E2'), 0)))
    $vb.GradientStops.Add((New-Object Windows.Media.GradientStop((Col (Acc)), 1)))
    $UI.VolFill.Background = $vb
}

# whole widget scales (sharp, same layout): Ctrl + scroll, or Ctrl + / Ctrl - / Ctrl 0
$WinScale = New-Object Windows.Media.ScaleTransform 1, 1
$UI.WinGrid.LayoutTransform = $WinScale
function Set-WinScale([double]$k) {
    $k = [Math]::Round([Math]::Min([double]1.8, [Math]::Max([double]0.7, $k)), 2)
    $S.Scale = $k
    $WinScale.ScaleX = $k; $WinScale.ScaleY = $k
    $window.Width = ($WIN_W + $(if ($EqOpen) { $BIG_CW } else { 0 })) * $k; $window.Height = $WIN_H * $k
    # keep it on the screen it's on
    $wa = Get-WidgetArea
    if ($window.Left + $window.Width -gt $wa.Right + 8) { $window.Left = [Math]::Max($wa.Left, $wa.Right - $window.Width + 4) }
    if ($window.Top + 60 * $k -gt $wa.Bottom) { $window.Top = [Math]::Max($wa.Top, $wa.Bottom - 120 * $k) }
    Queue-Save
}
Set-WinScale $S.Scale
$window.Add_PreviewMouseWheel({ param($src, $e)
    if ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) {
        Set-WinScale ($S.Scale + $(if ($e.Delta -gt 0) { 0.05 } else { -0.05 })); $e.Handled = $true } })

# no dotted focus rectangles anywhere (they showed up as stray dashed lines over the widget)
$noFocusBox = [Windows.Input.KeyboardFocusChangedEventHandler]{ param($src, $e) try { if ($e.NewFocus -is [Windows.FrameworkElement]) { $e.NewFocus.FocusVisualStyle = $null } } catch {} }
$window.AddHandler([Windows.Input.Keyboard]::PreviewGotKeyboardFocusEvent, $noFocusBox)
$window.Dispatcher.add_UnhandledException({ param($src, $e)
    try { Write-Log 'error' ($e.Exception.Message + ' | ' + ($e.Exception.ErrorRecord.InvocationInfo.PositionMessage -replace '\s+', ' ')) } catch {}
    $e.Handled = $true })
$window.Add_PreviewKeyDown({ param($src, $e)
    # typing in any box (search, preset name, profile...) never triggers the shortcuts
    if ([Windows.Input.Keyboard]::FocusedElement -is [Windows.Controls.Primitives.TextBoxBase]) { return }
    if ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) {
        switch ($e.Key) {
            { $_ -in 'OemPlus', 'Add' } { Set-WinScale ($S.Scale + 0.1); $e.Handled = $true; return }
            { $_ -in 'OemMinus', 'Subtract' } { Set-WinScale ($S.Scale - 0.1); $e.Handled = $true; return }
            { $_ -in 'D0', 'NumPad0' } { Set-WinScale 1.0; $e.Handled = $true; return }
        }
    }
    switch ($e.Key) {
        'Space' { $UI.PlayBtn.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); $e.Handled = $true }
        'Escape' { if ($BigEq) { Close-BigEq } else { Collapse }; $e.Handled = $true }
    } })

# ------------------------------------------------------------------ minimize to just the logo
# A small floating Unmusique mark. Drag it anywhere; click it to bring the full widget back.
# It glows in the accent colour while something is playing.
$MiniOn = $false
$ORB_LY = 290; $ORB_HW = 122; $ORB_HC = 66     # lyric column width, logo part width, logo centre inside it
# the logo window: a fixed-size lyric column + the logo part scaled by the logo size
# where everything sits in the logo window. The logo part is 122 x 112 (scaled); the symbol itself covers about
# 26..106 across and 16..96 down of that, so the lyric is placed a few pixels off the symbol's real edge.
$OrbL = @{ Pos = 'left'; HostX = 0.0; HostY = 0.0; W = 412.0; H = 112.0 }
function Compute-OrbLayout([string]$pos, [double]$ko) {
    $hw = $ORB_HW * $ko; $hh = 112 * $ko
    $lyH = [Math]::Ceiling(52 * [double]$S.LyricSize)          # room for two lines
    $gap = 6
    $Lo = @{ Pos = $pos }
    switch ($pos) {
        'right' { $Lo.HostX = 0; $lx = 106 * $ko + $gap; $Lo.W = $lx + $ORB_LY; $Lo.H = [Math]::Max($hh, $lyH); $Lo.HostY = ($Lo.H - $hh) / 2; $Lo.LyX = $lx; $Lo.LyY = ($Lo.H - $lyH) / 2 }
        'above' { $Lo.W = [Math]::Max($ORB_LY, $hw); $Lo.LyX = ($Lo.W - $ORB_LY) / 2; $Lo.LyY = 0; $Lo.HostX = ($Lo.W - $hw) / 2; $Lo.HostY = $lyH + $gap - 16 * $ko; $Lo.H = $Lo.HostY + $hh }
        'below' { $Lo.W = [Math]::Max($ORB_LY, $hw); $Lo.HostX = ($Lo.W - $hw) / 2; $Lo.HostY = 0; $Lo.LyX = ($Lo.W - $ORB_LY) / 2; $Lo.LyY = 96 * $ko + $gap; $Lo.H = $Lo.LyY + $lyH }
        default { $Lo.Pos = 'left'; $Lo.LyX = 0; $Lo.HostX = $ORB_LY + $gap - 26 * $ko; $Lo.W = $Lo.HostX + $hw; $Lo.H = [Math]::Max($hh, $lyH); $Lo.HostY = ($Lo.H - $hh) / 2; $Lo.LyY = ($Lo.H - $lyH) / 2 }
    }
    $Lo.LyH = $lyH
    return $Lo
}
function Apply-OrbLayout($Lo) {
    $script:OrbL = $Lo
    $OrbUI.OrbHost.Margin = New-Object Windows.Thickness($Lo.HostX, $Lo.HostY, 0, 0)
    $OrbUI.OrbLyric.Margin = New-Object Windows.Thickness($Lo.LyX, $Lo.LyY, 0, 0)
    $OrbUI.OrbLyric.Height = $Lo.LyH
    $al = switch ($Lo.Pos) { 'left' { 'Right' } 'right' { 'Left' } default { 'Center' } }
    $va = switch ($Lo.Pos) { 'above' { 'Bottom' } 'below' { 'Top' } default { 'Center' } }
    foreach ($tb in $OrbUI.OrbLyA, $OrbUI.OrbLyB) { $tb.TextAlignment = $al; $tb.VerticalAlignment = $va }
    $OrbWin.Width = $Lo.W; $OrbWin.Height = $Lo.H
}
# where the logo's centre sits inside that window (the logo moves to the left end when the lyrics flip to the right)
# the symbol's centre inside the logo window
function Orb-OffX([double]$ko) { return ($OrbL.HostX + $ORB_HC * $ko) }
function Orb-OffY([double]$ko) { return ($OrbL.HostY + 56 * $ko) }
$orbXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Unmusique" Width="412" Height="112" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize" Opacity="0">
  <Window.Resources>
    <!-- tooltips: dark rounded glass that fades and rises in, instead of the plain white box -->
    <Style TargetType="ToolTip">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Placement" Value="Top"/>
      <Setter Property="VerticalOffset" Value="-2"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI"/>
      <Setter Property="Template"><Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border x:Name="tb" Margin="12" CornerRadius="10" Background="#F2141217" BorderBrush="#30FFFFFF" BorderThickness="1"
                  Padding="11,7" MaxWidth="270" Opacity="0" RenderTransformOrigin="0.5,1">
            <Border.RenderTransform><TransformGroup><ScaleTransform x:Name="ts" ScaleX="0.96" ScaleY="0.96"/><TranslateTransform x:Name="tt" Y="5"/></TransformGroup></Border.RenderTransform>
            <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.55" Color="#000000"/></Border.Effect>
            <ContentPresenter TextElement.Foreground="#ECECF2" TextElement.FontSize="11.5" TextElement.FontWeight="SemiBold">
              <ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsOpen" Value="True">
              <Trigger.EnterActions><BeginStoryboard><Storyboard>
                <DoubleAnimation Storyboard.TargetName="tb" Storyboard.TargetProperty="Opacity" From="0" To="1" Duration="0:0:0.16"/>
                <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="Y" From="5" To="0" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleX" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
                <DoubleAnimation Storyboard.TargetName="ts" Storyboard.TargetProperty="ScaleY" From="0.96" To="1" Duration="0:0:0.22"><DoubleAnimation.EasingFunction><QuinticEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
              </Storyboard></BeginStoryboard></Trigger.EnterActions>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value></Setter>
    </Style>
  </Window.Resources>
  <Grid x:Name="OrbRoot">
    <!-- the current lyric line, next to the logo (left / right / above / below - Settings > Lyrics beside the logo).
         Its size follows Settings > Lyric size only, never the logo size. Both are placed in code so they always hug. -->
    <Grid x:Name="OrbLyric" Width="290" HorizontalAlignment="Left" VerticalAlignment="Top" IsHitTestVisible="False" Opacity="0" ClipToBounds="False">
      <Grid.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="1" Opacity="0.95" Color="#000000"/></Grid.Effect>
      <TextBlock x:Name="OrbLyA" Text="" Foreground="#F4F4F8" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="15.5" FontWeight="Bold"
                 TextAlignment="Right" TextWrapping="Wrap" VerticalAlignment="Center" Opacity="0">
        <TextBlock.RenderTransform><TranslateTransform x:Name="OrbLyAY"/></TextBlock.RenderTransform>
      </TextBlock>
      <TextBlock x:Name="OrbLyB" Text="" Foreground="#F4F4F8" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="15.5" FontWeight="Bold"
                 TextAlignment="Right" TextWrapping="Wrap" VerticalAlignment="Center" Opacity="0">
        <TextBlock.RenderTransform><TranslateTransform x:Name="OrbLyBY"/></TextBlock.RenderTransform>
      </TextBlock>
    </Grid>
    <!-- the logo part: this is what the logo size scales -->
    <Grid x:Name="OrbHost" Width="122" Height="112" HorizontalAlignment="Left" VerticalAlignment="Top">
    <Canvas x:Name="OrbFx" IsHitTestVisible="False"/>
    <!-- live tempo under the logo (Settings > BPM counter) -->
    <TextBlock x:Name="OrbBpm" Visibility="Collapsed" Text="" Width="80" TextAlignment="Center" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,0"
               Foreground="#E6E6EE" FontSize="9.5" FontWeight="Bold" Opacity="0" IsHitTestVisible="False">
      <TextBlock.Effect><DropShadowEffect BlurRadius="6" ShadowDepth="0" Opacity="0.9" Color="#000000"/></TextBlock.Effect>
    </TextBlock>
    <Grid x:Name="Orb" Width="92" Height="92" HorizontalAlignment="Right" Margin="0,0,10,0" RenderTransformOrigin="0.5,0.5" Cursor="Hand" Background="#01000000">
      <Grid.RenderTransform><TransformGroup>
        <ScaleTransform x:Name="OrbScale" ScaleX="1" ScaleY="1"/><TranslateTransform x:Name="OrbShake"/>
      </TransformGroup></Grid.RenderTransform>
      <!-- colour-split ghosts of the logo that jump out on every beat -->
      <Rectangle x:Name="OrbRed" Width="80" Height="80" Fill="#FF2B4A" Opacity="0" IsHitTestVisible="False">
        <Rectangle.RenderTransform><TranslateTransform x:Name="OrbRedX"/></Rectangle.RenderTransform>
      </Rectangle>
      <Rectangle x:Name="OrbCyan" Width="80" Height="80" Fill="#2BE7FF" Opacity="0" IsHitTestVisible="False">
        <Rectangle.RenderTransform><TranslateTransform x:Name="OrbCyanX"/></Rectangle.RenderTransform>
      </Rectangle>
      <!-- a soft dark shadow under the symbol so it stands out on light backgrounds too -->
      <!-- the white sticker edge (Fete de la vanille) -->
      <Rectangle x:Name="OrbEdge" Width="80" Height="80" Visibility="Collapsed" IsHitTestVisible="False"/>
      <!-- the Ciao ouroboros: a snake biting its tail that turns round the symbol while music plays -->
      <!-- drawn once into a cached picture that the graphics card just turns, so the spin stays smooth -->
      <Grid x:Name="OrbRing" Width="90" Height="90" Visibility="Collapsed" IsHitTestVisible="False" RenderTransformOrigin="0.5,0.5">
        <Grid.CacheMode><BitmapCache RenderAtScale="2" SnapsToDevicePixels="False"/></Grid.CacheMode>
        <Grid.RenderTransform><RotateTransform x:Name="OrbRingRot" Angle="0"/></Grid.RenderTransform>
        <Grid Margin="-6">
          <Grid.Effect><DropShadowEffect x:Name="OrbRingGlow" BlurRadius="10" ShadowDepth="0" Opacity="0.5" Color="#000000"/></Grid.Effect>
          <Grid Margin="6">
            <Rectangle x:Name="OrbRingBody"/>
            <Rectangle x:Name="OrbRingLine"/>
          </Grid>
        </Grid>
      </Grid>
      <Rectangle x:Name="OrbShadow" Width="80" Height="80" Fill="#000000" Opacity="0.45" IsHitTestVisible="False">
        <Rectangle.Effect><BlurEffect Radius="6"/></Rectangle.Effect>
        <Rectangle.RenderTransform><TranslateTransform Y="1.5"/></Rectangle.RenderTransform>
      </Rectangle>
      <!-- just the Unmusique symbol, filled with the song's colour and glowing in it -->
      <Rectangle x:Name="OrbLogo" Width="80" Height="80" IsHitTestVisible="False" RenderTransformOrigin="0.5,0.5">
        <Rectangle.Fill><SolidColorBrush x:Name="OrbTint" Color="#E6E6EE"/></Rectangle.Fill>
        <Rectangle.RenderTransform><RotateTransform x:Name="OrbLogoRot" Angle="0"/></Rectangle.RenderTransform>
        <Rectangle.Effect><DropShadowEffect x:Name="OrbGlow" BlurRadius="28" ShadowDepth="0" Color="#E6E6EE" Opacity="0.6"/></Rectangle.Effect>
      </Rectangle>
      <!-- the design's outlines and inner drawing (Mi amor's heart, the vanille sticker lines) -->
      <Rectangle x:Name="OrbLine" Width="80" Height="80" Visibility="Collapsed" IsHitTestVisible="False" RenderTransformOrigin="0.5,0.5"/>
      <!-- glass sheen: a soft light across the top of the symbol (Glass style) -->
      <Rectangle x:Name="OrbSheen" Width="80" Height="80" Opacity="0" IsHitTestVisible="False">
        <Rectangle.Fill>
          <LinearGradientBrush StartPoint="0.1,0" EndPoint="0.6,0.9">
            <GradientStop Color="#C8FFFFFF" Offset="0"/><GradientStop Color="#30FFFFFF" Offset="0.45"/><GradientStop Color="#00FFFFFF" Offset="0.7"/>
          </LinearGradientBrush>
        </Rectangle.Fill>
      </Rectangle>
      <Rectangle x:Name="OrbFlash" Width="80" Height="80" Fill="#FFFFFF" Opacity="0" IsHitTestVisible="False"/>
    </Grid>
    </Grid>
  </Grid>
</Window>
'@
$OrbWin = [Windows.Markup.XamlReader]::Parse($orbXaml)
$OrbUI = @{}
foreach ($n in 'OrbRoot','OrbHost','Orb','OrbScale','OrbGlow','OrbTint','OrbLogo','OrbShadow','OrbLyric','OrbLyA','OrbLyB','OrbLyAY','OrbLyBY','OrbFx','OrbLogoRot','OrbFlash','OrbShake','OrbRed','OrbCyan','OrbRedX','OrbCyanX','OrbBpm','OrbSheen','OrbEdge','OrbRing','OrbRingRot','OrbRingGlow','OrbRingBody','OrbRingLine','OrbLine') { $OrbUI[$n] = $OrbWin.FindName($n) }
$OrbUI.OrbLine.RenderTransform = $OrbUI.OrbLogo.RenderTransform
foreach ($tw in $OrbUI.OrbEdge, $OrbUI.OrbSheen) { $tw.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $tw.RenderTransform = $OrbUI.OrbLogo.RenderTransform }
$shTg = New-Object Windows.Media.TransformGroup; $shTg.Children.Add($OrbUI.OrbLogo.RenderTransform); $shTg.Children.Add((New-Object Windows.Media.TranslateTransform 0, 1.5))
$OrbUI.OrbShadow.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5); $OrbUI.OrbShadow.RenderTransform = $shTg
if ($markBmp) { foreach ($gh in $OrbUI.OrbRed, $OrbUI.OrbCyan, $OrbUI.OrbLogo, $OrbUI.OrbFlash, $OrbUI.OrbShadow, $OrbUI.OrbSheen) { $gb = New-Object Windows.Media.ImageBrush $markBmp; $gb.Stretch = 'Uniform'; $gh.OpacityMask = $gb } }
$OrbGlowP = [Windows.Media.Effects.DropShadowEffect]::OpacityProperty
# ---- logo designs (Settings > Minimized logo > Design): the Unmusique symbol, Mi amor, Fete de la vanille and Ciao.
# Each design is a few see-through layers (body, outline, sticker edge, the Ciao snake ring) so every colour and finish
# still works on it. "Design colours" uses the colours the artwork was drawn in.
function Load-Design([string]$f) { return (Load-Bitmap (Join-Path $AppDir $f)) }
$Designs = [ordered]@{
    unmusique = @{ Label = 'Unmusique'; Body = $markBmp; Mask = $markBmp; Size = 80 }
    amor      = @{ Label = 'Mi amor'; Body = (Load-Design 'design-amor-body.png'); Line = (Load-Design 'design-amor-line.png'); Mask = (Load-Design 'design-amor-mask.png'); Size = 86
                   Own = @{ C = '#D3CCCA'; Line = '#C2457F'; Glow = '#6CD5DB' } }
    vanille   = @{ Label = ('F' + [char]0x00EA + 'te de la vanille'); Body = (Load-Design 'design-amor-body.png'); Line = (Load-Design 'design-amor-line.png'); Edge = (Load-Design 'design-vanille-edge.png'); Mask = (Load-Design 'design-vanille-mask.png'); Size = 86; Pastel = $true
                   Own = @{ C = '#F5AFC6'; Line = '#FFF7FA'; Edge = '#FFFFFF'; Glow = '#FF9DC0' } }
    ciao      = @{ Label = 'Ciao'; Body = $markBmp; Mask = $markBmp; Size = 46; RingBody = (Load-Design 'design-ciao-ring-body.png'); RingLine = (Load-Design 'design-ciao-ring-line.png')
                   Own = @{ C = '#EEECF2'; Ring = '#ECE8E2'; RingLine = '#16140F'; Glow = '#E8E0D2' } }
    # drawn by 40: the spiral eye in red pencil
    # just the line art, nothing behind it: the pencil strokes take the logo colour (red in the drawing's own colours)
    sisterhood = @{ Label = 'Sisterhood'; Body = (Load-Design 'design-sisterhood-body.png'); Mask = (Load-Design 'design-sisterhood-body.png'); Size = 84
                   Own = @{ C = '#9E1F40'; Glow = '#B3304F' } }
    sisterbrow = @{ Label = 'Sisterhood (brow)'; Body = (Load-Design 'design-sisterhood-brow.png'); Mask = (Load-Design 'design-sisterhood-brow.png'); Size = 84
                   Own = @{ C = '#9E1F40'; Glow = '#B3304F' } }
}
function Get-Design {
    $dz = $Designs[[string]$S.LogoDesign]
    if (-not $dz -or -not $dz.Body -or ($dz.RingBody -eq $null -and [string]$S.LogoDesign -eq 'ciao')) { $dz = $Designs['unmusique'] }
    return $dz
}
function New-Mask($bmp) { if (-not $bmp) { return $null }; $mb = New-Object Windows.Media.ImageBrush $bmp; $mb.Stretch = 'Uniform'; return $mb }
# puts the chosen design's artwork onto a set of logo layers (the real logo and the two previews share this)
function Set-DesignLayers($lay, [double]$k) {
    $dz = Get-Design
    $sz = [double]$dz.Size * $k
    foreach ($r1 in $lay.Ghosts) { $r1.Width = $sz; $r1.Height = $sz; $r1.OpacityMask = New-Mask $dz.Mask }
    $lay.Logo.Width = $sz; $lay.Logo.Height = $sz; $lay.Logo.OpacityMask = New-Mask $dz.Body
    $lay.Line.Width = $sz; $lay.Line.Height = $sz
    if ($dz.Line) { $lay.Line.OpacityMask = New-Mask $dz.Line; $lay.Line.Visibility = 'Visible' } else { $lay.Line.Visibility = 'Collapsed' }
    $lay.Edge.Width = $sz; $lay.Edge.Height = $sz
    if ($dz.Edge) { $lay.Edge.OpacityMask = New-Mask $dz.Edge; $lay.Edge.Visibility = 'Visible' } else { $lay.Edge.Visibility = 'Collapsed' }
    if ($dz.RingBody) {
        $lay.Ring.Width = 80 * $k; $lay.Ring.Height = 80 * $k; $lay.Ring.Visibility = 'Visible'
        $lay.RingBody.OpacityMask = New-Mask $dz.RingBody; $lay.RingLine.OpacityMask = New-Mask $dz.RingLine
    } else { $lay.Ring.Visibility = 'Collapsed' }
}
# brush for a finish (solid / glass / neon / transparent) in a colour, two-tone aware
function Get-FinishFill($c, $c2) {
    switch ([string]$S.LogoStyle) {
        'glass' { return (New-Grad @(0, 0) @(0.7, 1) @(@((Mix-Col $c 0.55 255 255 255 235), 0), @(([Windows.Media.Color]::FromArgb(150, $c.R, $c.G, $c.B)), 0.45), @((Mix-Col $c2 0.35 0 0 0 205), 1))) }
        'neon'  { return (New-Grad @(0, 0) @(1, 1) @(@(([Windows.Media.Color]::FromArgb(120, $c.R, $c.G, $c.B)), 0), @(([Windows.Media.Color]::FromArgb(120, $c2.R, $c2.G, $c2.B)), 1))) }
        'clear' { return (New-Grad @(0, 0) @(1, 1) @(@(([Windows.Media.Color]::FromArgb(110, $c.R, $c.G, $c.B)), 0), @(([Windows.Media.Color]::FromArgb(110, $c2.R, $c2.G, $c2.B)), 1))) }
        default { if ($c -eq $c2) { return (New-Object Windows.Media.SolidColorBrush $c) }; return (New-Grad @(0, 0) @(1, 1) @(@($c, 0), @($c2, 1))) }
    }
}
function With-Alpha($c, [int]$a) { return [Windows.Media.Color]::FromArgb([byte]$a, $c.R, $c.G, $c.B) }
$OrbLayers = @{ Ghosts = @($OrbUI.OrbRed, $OrbUI.OrbCyan, $OrbUI.OrbFlash, $OrbUI.OrbShadow, $OrbUI.OrbSheen); Logo = $OrbUI.OrbLogo; Line = $OrbUI.OrbLine; Edge = $OrbUI.OrbEdge; Ring = $OrbUI.OrbRing; RingBody = $OrbUI.OrbRingBody; RingLine = $OrbUI.OrbRingLine }
try { Set-DesignLayers $OrbLayers 1.0 } catch {}
# the symbol's colour: the song's colour (or your accent when there's no art)
# ---- the minimized logo's look (Settings > Minimized logo): style, colour, two-tone, opacity, glow, shadow.
# Every style is built from the colour you picked, so Glass / Neon / Transparent all follow it.
function Get-LogoColour {
    switch -Regex ([string]$S.LogoColor) {
        '^accent$' { return (Get-Vivid (Col (Acc))) }
        '^design$' { $dz = Get-Design; if ($dz.Own) { return (Col $dz.Own.C) }; return (Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))) }
        '^#[0-9A-Fa-f]{6}$' { return (Col $S.LogoColor) }
        default    { return (Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))) }
    }
}
function Mix-Col($c, [double]$t, [int]$r2, [int]$g2, [int]$b2, [int]$a = 255) {
    return [Windows.Media.Color]::FromArgb([byte]$a, [byte]($c.R + ($r2 - $c.R) * $t), [byte]($c.G + ($g2 - $c.G) * $t), [byte]($c.B + ($b2 - $c.B) * $t))
}
# the second colour for two-tone: the same colour turned a little round the colour wheel
function Shift-Hue($c, [double]$deg) {
    $cr1 = $c.R / 255.0; $cg1 = $c.G / 255.0; $cb1 = $c.B / 255.0
    $cosA = [Math]::Cos($deg * [Math]::PI / 180); $sinA = [Math]::Sin($deg * [Math]::PI / 180)
    $m00 = $cosA + (1 - $cosA) / 3; $m01 = (1 - $cosA) / 3 - [Math]::Sqrt(1 / 3.0) * $sinA; $m02 = (1 - $cosA) / 3 + [Math]::Sqrt(1 / 3.0) * $sinA
    $nr = $cr1 * $m00 + $cg1 * $m01 + $cb1 * $m02; $ng = $cr1 * $m02 + $cg1 * $m00 + $cb1 * $m01; $nb = $cr1 * $m01 + $cg1 * $m02 + $cb1 * $m00
    return [Windows.Media.Color]::FromRgb([byte][Math]::Max(0, [Math]::Min(255, $nr * 255)), [byte][Math]::Max(0, [Math]::Min(255, $ng * 255)), [byte][Math]::Max(0, [Math]::Min(255, $nb * 255)))
}
function New-Grad($p1, $p2, $stops) {
    $gb = New-Object Windows.Media.LinearGradientBrush
    $gb.StartPoint = New-Object Windows.Point($p1[0], $p1[1]); $gb.EndPoint = New-Object Windows.Point($p2[0], $p2[1])
    foreach ($gs in $stops) { $gb.GradientStops.Add((New-Object Windows.Media.GradientStop($gs[0], [double]$gs[1]))) }
    return $gb
}
# builds the fill and glow for the chosen style; used by the real logo and the preview in Settings
function Get-LogoLook {
    $dz = Get-Design
    $own = ($dz.Own -and [string]$S.LogoColor -eq 'design')
    $c = Get-LogoColour
    if ($dz.Pastel -and -not $own) { $c = Mix-Col $c 0.42 255 255 255 }     # the vanille design stays soft and creamy in any colour
    $c2 = $(if ($S.LogoGrad) { Shift-Hue $c 55 } elseif ($dz.Pastel) { Mix-Col $c 0.45 255 255 255 } else { $c })
    $lk = @{ Colour = $c; Sheen = 0.0; Shadow = [bool]$S.LogoShadow; Opacity = [double]$S.LogoOpacity; GlowR = 28; GlowBase = 0.6 }
    $lk.Fill = Get-FinishFill $c $c2
    switch ([string]$S.LogoStyle) {
        'glass' { $lk.Sheen = 0.6; $lk.GlowR = 18; $lk.GlowBase = 0.45 }
        'neon'  { $lk.GlowR = 26; $lk.GlowBase = 1.0; $lk.Shadow = $false }
        'clear' { $lk.GlowR = 10; $lk.GlowBase = 0.0; $lk.Shadow = $false }
    }
    $la = $(switch ([string]$S.LogoStyle) { 'clear' { 150 } 'glass' { 225 } default { 255 } })
    # outlines: the artwork's own colour, a deeper shade of yours, or bright light for Neon
    $lc = $(if ($own -and $dz.Own.Line) { Col $dz.Own.Line } elseif ($dz.Pastel) { Mix-Col $c 0.85 255 255 255 } else { Mix-Col $c 0.55 20 10 25 })
    if ([string]$S.LogoStyle -eq 'neon') { $lc = $(if ($dz.Pastel) { Col '#FFFFFF' } else { Mix-Col $(if ($own -and $dz.Own.Line) { Col $dz.Own.Line } else { $c }) 0.3 255 255 255 }) }
    $lk.Line = New-Object Windows.Media.SolidColorBrush (With-Alpha $lc $la)
    $ec = $(if ($own -and $dz.Own.Edge) { Col $dz.Own.Edge } else { Mix-Col $c 0.9 255 255 255 })
    $lk.Edge = New-Object Windows.Media.SolidColorBrush (With-Alpha $ec $(switch ([string]$S.LogoStyle) { 'clear' { 90 } 'neon' { 70 } 'glass' { 175 } default { 255 } }))
    # the Ciao snake: its sketch colours, or your colour a little deeper so the symbol inside stays the star
    $rc = $(if ($own -and $dz.Own.Ring) { Col $dz.Own.Ring } else { Mix-Col $c 0.3 40 40 46 })
    $rl = $(if ($own -and $dz.Own.RingLine) { Col $dz.Own.RingLine } else { Mix-Col $c 0.78 8 8 12 })
    $lk.RingBody = Get-FinishFill $rc $(if ($S.LogoGrad) { Shift-Hue $rc 55 } else { $rc })
    $lk.RingLine = New-Object Windows.Media.SolidColorBrush (With-Alpha $(if ([string]$S.LogoStyle -eq 'neon') { Mix-Col $c 0.3 255 255 255 } else { $rl }) $la)
    if ($own -and $dz.Own.Glow) { $lk.Colour = Col $dz.Own.Glow }
    switch ([string]$S.LogoGlow) { 'off' { $lk.GlowBase = 0.0 } 'strong' { $lk.GlowBase = [Math]::Min(1.0, $lk.GlowBase + 0.35); $lk.GlowR = $lk.GlowR + 12 } }
    return $lk
}
function Set-OrbColour {
    if (-not $OrbUI) { return }
    $lk = Get-LogoLook
    $OrbUI.OrbLogo.Fill = $lk.Fill
    $OrbUI.OrbLine.Fill = $lk.Line; $OrbUI.OrbEdge.Fill = $lk.Edge
    $OrbUI.OrbRingBody.Fill = $lk.RingBody; $OrbUI.OrbRingLine.Fill = $lk.RingLine
    $OrbUI.OrbRingGlow.Color = $lk.Colour; $OrbUI.OrbRingGlow.Opacity = [Math]::Min(0.8, 0.25 + $lk.GlowBase * 0.5)
    $OrbUI.OrbGlow.Color = $lk.Colour; $OrbUI.OrbGlow.BlurRadius = $lk.GlowR
    $script:LogoGlowBase = $lk.GlowBase
    $OrbUI.OrbSheen.Opacity = $lk.Sheen
    $OrbUI.OrbShadow.Visibility = $(if ($lk.Shadow) { 'Visible' } else { 'Collapsed' })
    if ($MiniOn) { $OrbUI.Orb.BeginAnimation($OP, $null); $OrbUI.Orb.Opacity = $lk.Opacity }
    if (-not $beatTimer.IsEnabled) { $OrbUI.OrbGlow.BeginAnimation($OrbGlowP, $null); $OrbUI.OrbGlow.Opacity = $lk.GlowBase }
}
$LogoGlowBase = 0.6

# same hue, but rich and saturated (album colours come out pastel for the widget's tint)
function Get-Vivid($c) {
    $cr0 = $c.R / 255.0; $cg0 = $c.G / 255.0; $cb0 = $c.B / 255.0
    $mx = [Math]::Max($cr0, [Math]::Max($cg0, $cb0)); $mn = [Math]::Min($cr0, [Math]::Min($cg0, $cb0)); $d = $mx - $mn
    if ($d -lt 0.02) { return [Windows.Media.Color]::FromRgb(240, 240, 246) }     # grey art stays bright white
    if ($mx -eq $cr0) { $h = (($cg0 - $cb0) / $d) % 6 } elseif ($mx -eq $cg0) { $h = ($cb0 - $cr0) / $d + 2 } else { $h = ($cr0 - $cg0) / $d + 4 }
    $h = $h * 60; if ($h -lt 0) { $h += 360 }
    $sat = 0.9; $lit = 0.62
    $cc = (1 - [Math]::Abs(2 * $lit - 1)) * $sat; $xx = $cc * (1 - [Math]::Abs((($h / 60) % 2) - 1)); $m0 = $lit - $cc / 2
    switch ([int][Math]::Floor($h / 60) % 6) {
        0 { $rr = $cc; $gg = $xx; $bb = 0 } 1 { $rr = $xx; $gg = $cc; $bb = 0 } 2 { $rr = 0; $gg = $cc; $bb = $xx }
        3 { $rr = 0; $gg = $xx; $bb = $cc } 4 { $rr = $xx; $gg = 0; $bb = $cc } default { $rr = $cc; $gg = 0; $bb = $xx }
    }
    return [Windows.Media.Color]::FromRgb([byte](($rr + $m0) * 255), [byte](($gg + $m0) * 255), [byte](($bb + $m0) * 255))
}
foreach ($ot in $OrbUI.OrbLyA, $OrbUI.OrbLyB) { $ot.FontFamily = $window.FontFamily }
$OrbScaleT = New-Object Windows.Media.ScaleTransform 1, 1
$OrbUI.OrbHost.LayoutTransform = $OrbScaleT
$OrbSX = [Windows.Media.ScaleTransform]::ScaleXProperty
$OrbSY = [Windows.Media.ScaleTransform]::ScaleYProperty

# the logo's "home": the exact spot it was maximised from, so minimising returns it right there (not to the
# widget's minimize button, which sits on the far corner of the card)
function Logo-Center { $ko = [double]$S.LogoScale; return (New-Object Windows.Point(($OrbWin.Left + (Orb-OffX $ko)), ($OrbWin.Top + (Orb-OffY $ko)))) }
function Set-LogoHome([Windows.Point]$p) { $S.LogoHomeX = $p.X; $S.LogoHomeY = $p.Y }
function Get-LogoSpot {
    # the centre of the minimize button: the logo appears right where you clicked it, and the widget
    # comes back with that button under the logo
    try { $UI.WinGrid.UpdateLayout(); return $UI.MiniBtn.TranslatePoint((New-Object Windows.Point(15, 15)), $window) }
    catch { return (New-Object Windows.Point((310 * $S.Scale), (56 * $S.Scale))) }
}
function Pop-Orb([double]$from, [double]$to, [int]$ms) {
    foreach ($prop in $OrbSX, $OrbSY) {
        $pa = New-Object Windows.Media.Animation.DoubleAnimation
        $pa.From = $from; $pa.To = $to; $pa.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($ms))
        $be = New-Object Windows.Media.Animation.BackEase; $be.EasingMode = 'EaseOut'; $be.Amplitude = 0.45; $pa.EasingFunction = $be
        $OrbUI.OrbScale.BeginAnimation($prop, $pa)
    }
}
# the whole widget zooms into / out of the minimize button, so it reads as one smooth motion with the logo
$MainZoom = New-Object Windows.Media.ScaleTransform 1, 1
$UI.WinGrid.RenderTransform = $MainZoom
$ZoomSX = [Windows.Media.ScaleTransform]::ScaleXProperty
$ZoomSY = [Windows.Media.ScaleTransform]::ScaleYProperty
function Snap($el, $prop, [double]$val) { $el.BeginAnimation($prop, $null); $el.SetValue($prop, $val) }
# aim the card's shrink at a point on screen (used so it collapses toward the logo's home corner)
function Set-ZoomToward([double]$sx, [double]$sy) {
    try {
        $k = [double]$S.Scale; if ($k -le 0) { $k = 1 }
        $UI.WinGrid.UpdateLayout()
        $MainZoom.CenterX = ($sx - $window.Left) / $k
        $MainZoom.CenterY = ($sy - $window.Top) / $k
    } catch { Set-ZoomCenter }
}
function Set-ZoomCenter {
    try {
        $UI.WinGrid.UpdateLayout()
        $zc = $UI.MiniBtn.TranslatePoint((New-Object Windows.Point(15, 15)), $UI.WinGrid)
        $MainZoom.CenterX = $zc.X; $MainZoom.CenterY = $zc.Y
    } catch {}
}
function Zoom-Main([double]$from, [double]$to, [int]$ms, [string]$ease) {
    foreach ($prop in $ZoomSX, $ZoomSY) {
        $za = New-Object Windows.Media.Animation.DoubleAnimation
        $za.From = $from; $za.To = $to; $za.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($ms))
        $za.EasingFunction = New-Ease $ease
        $MainZoom.BeginAnimation($prop, $za)
    }
}
function Expand-Now {
    # open straight into the full card, no pill-to-card grow
    Expand
    Snap $UI.Shell ([Windows.FrameworkElement]::WidthProperty) $CARD_W
    Snap $UI.Shell ([Windows.FrameworkElement]::HeightProperty) $CARD_H
    Snap $UI.PillLayer $OP 0; Snap $UI.CardLayer $OP 1; Snap $UI.FloatLyric $OP 0
}
function Collapse-Now {
    Collapse
    Snap $UI.Shell ([Windows.FrameworkElement]::WidthProperty) $PILL_W
    Snap $UI.Shell ([Windows.FrameworkElement]::HeightProperty) $PILL_H
    Snap $UI.CardLayer $OP 0; Snap $UI.PillLayer $OP 1
}

$orbHider = New-Object Windows.Threading.DispatcherTimer
$orbHider.Interval = [TimeSpan]::FromMilliseconds(560)
$orbHider.Add_Tick({ $orbHider.Stop(); if (-not $MiniOn) { $OrbWin.Hide(); $OrbUI.OrbFx.Children.Clear() } })
$mainFxDone = New-Object Windows.Threading.DispatcherTimer
$mainFxDone.Interval = [TimeSpan]::FromMilliseconds(520)
$mainFxDone.Add_Tick({ $mainFxDone.Stop(); if (-not $MiniOn) { $UI.WinGrid.Effect = $null } })

function Minimize-ToLogo {
    if ($MiniOn) { return }
    # remember if the full EQ was out, so bringing it back returns it just as it was
    $script:ReopenBig = [bool]$BigEq
    if ($BigEq) { try { Close-BigEq -Instant } catch {} }
    $script:MiniOn = $true
    $orbHider.Stop(); $mainFxDone.Stop()
    $k = [double]$S.Scale
    Size-Orb
    $ko = [double]$S.LogoScale
    $spot = Get-LogoSpot
    if ($null -ne $S.LogoHomeX -and $null -ne $S.LogoHomeY) {
        # back to where you maximised it from
        $OrbWin.Left = [double]$S.LogoHomeX - (Orb-OffX $ko); $OrbWin.Top = [double]$S.LogoHomeY - (Orb-OffY $ko)
    } else {
        # first ever minimise: by the button, and remember it as home
        $OrbWin.Left = $window.Left + $spot.X - (Orb-OffX $ko); $OrbWin.Top = $window.Top + $spot.Y - (Orb-OffY $ko)
    }
    try { Clamp-Orb } catch {}
    Set-LogoHome (Logo-Center)
    Update-OrbSide
    if ($window.IsVisible) {
        # the card gets pulled toward the logo's home: it shrinks, blurs and fades in one quick motion
        Set-ZoomToward ([double]$S.LogoHomeX) ([double]$S.LogoHomeY)
        Zoom-Main 1 0.18 300 'In'
        $mb = New-Object Windows.Media.Effects.BlurEffect; $mb.Radius = 0; $mb.RenderingBias = 'Performance'
        $UI.WinGrid.Effect = $mb
        Tween $mb ([Windows.Media.Effects.BlurEffect]::RadiusProperty) 0 16 300 0 'In'
        $hideMain = New-Object Windows.Media.Animation.DoubleAnimation
        $hideMain.From = 1; $hideMain.To = 0; $hideMain.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(300))
        $hideMain.EasingFunction = New-Ease 'In'
        $hideMain.Add_Completed({
            if (-not $MiniOn) { return }
            $window.Hide()
            $UI.WinGrid.Effect = $null
            Snap $UI.WinGrid $OP 1; Snap $MainZoom $ZoomSX 1; Snap $MainZoom $ZoomSY 1
            Collapse-Now })
        $UI.WinGrid.BeginAnimation($OP, $hideMain)
    } else { Collapse-Now }
    # the logo forms where it went: rings pull in, then it bursts into place spinning, with a flash and sparks
    $fxc = $OrbUI.OrbFx; $fxc.Children.Clear()
    $ocx = $ORB_HC; $ocy = 56
    $acc = Acc
    $OrbWin.BeginAnimation($OP, $null); $OrbWin.Opacity = 1
    $OrbUI.Orb.Opacity = 0
    $OrbWin.Show()
    Fx-Ring $fxc $ocx $ocy 100 '#FFFFFF' 60 300 1.9 0.35 0.5 1.4 'In'
    Fx-Ring $fxc $ocx $ocy 100 $acc 140 280 1.6 0.35 0.45 1.2 'In'
    Keys $OrbUI.Orb $OP @(@(0, 0), @(300, 0, 'Linear'), @(340, ([double]$S.LogoOpacity), 'Linear'))
    $OrbUI.OrbScale.BeginAnimation($OrbSX, $null); $OrbUI.OrbScale.BeginAnimation($OrbSY, $null)
    Keys $OrbUI.OrbScale $OrbSX @(@(0, 0.15), @(300, 0.15, 'Linear'), @(780, 1, 'Back'))
    Keys $OrbUI.OrbScale $OrbSY @(@(0, 0.15), @(300, 0.15, 'Linear'), @(780, 1, 'Back'))
    Keys $OrbUI.OrbLogoRot ([Windows.Media.RotateTransform]::AngleProperty) @(@(0, -220), @(300, -220, 'Linear'), @(860, 0, 'Out'))
    Keys $OrbUI.OrbFlash $OP @(@(0, 0), @(300, 0, 'Linear'), @(340, 0.9, 'Linear'), @(700, 0, 'Soft'))
    Fx-Ring $fxc $ocx $ocy 64 '#FFFFFF' 320 600 0.8 1.7 0.8 1.8
    Fx-Burst $fxc $ocx $ocy 12 @($acc, '#FFFFFF') 330 42 520
    Fx-Arc $fxc $ocx $ocy 40 $acc 340 700 120 300 0.85 1.6
    Update-Orb
    $Ly.Current = -2; Update-OrbLyric $true
    Queue-Save
}
function Restore-FromLogo {
    if (-not $MiniOn) { return }
    Set-LogoHome (Logo-Center)   # this corner is where the widget is maximising from; it returns here
    $script:MiniOn = $false
    $orbHider.Stop(); $mainFxDone.Stop()
    $k = [double]$S.Scale
    # open the card first (hidden) so the button sits exactly under the logo
    Snap $UI.WinGrid $OP 0
    # move to the logo first so the card opens the right way (pill ends up by the logo, not flipped to the far edge)
    $window.Left = $OrbWin.Left; $window.Top = $OrbWin.Top
    Expand-Now
    $spot = Get-LogoSpot
    # the display the logo is on (it used to always use the main display, which pulled the widget over there)
    $wa = Get-AreaAt ($OrbWin.Left + $OrbWin.ActualWidth / 2) ($OrbWin.Top + $OrbWin.ActualHeight / 2)
    $ko = [double]$S.LogoScale
    $nl = $OrbWin.Left + (Orb-OffX $ko) - $spot.X; $nt = $OrbWin.Top + (Orb-OffY $ko) - $spot.Y
    $nl = [Math]::Max($wa.Left - 26 * $k, [Math]::Min($nl, $wa.Right - $window.Width + 4))
    $nt = [Math]::Max($wa.Top - 22 * $k, [Math]::Min($nt, $wa.Bottom - ($CARD_H + 30) * $k))
    $window.Left = $nl; $window.Top = $nt
    $window.BeginAnimation([Windows.Window]::OpacityProperty, $null); $window.Opacity = 1
    # the logo winds up and bursts: it spins, shrinks and flashes while a shockwave rolls out
    $fxc = $OrbUI.OrbFx; $fxc.Children.Clear()
    $ocx = $ORB_HC; $ocy = 56
    $acc = Acc
    $OrbUI.OrbScale.BeginAnimation($OrbSX, $null); $OrbUI.OrbScale.BeginAnimation($OrbSY, $null)
    Keys $OrbUI.OrbScale $OrbSX @(@(0, $OrbUI.OrbScale.ScaleX), @(90, 1.18, 'Out'), @(300, 0.1, 'In'))
    Keys $OrbUI.OrbScale $OrbSY @(@(0, $OrbUI.OrbScale.ScaleY), @(90, 1.18, 'Out'), @(300, 0.1, 'In'))
    Tween $OrbUI.OrbLogoRot ([Windows.Media.RotateTransform]::AngleProperty) 0 240 300 0 'In'
    Keys $OrbUI.OrbFlash $OP @(@(0, 0), @(120, 0.85, 'Soft'), @(300, 0, 'Soft'))
    Keys $OrbUI.Orb $OP @(@(0, $OrbUI.Orb.Opacity), @(240, $OrbUI.Orb.Opacity, 'Linear'), @(300, 0, 'Linear'))
    Update-OrbLyric $false
    Fx-Ring $fxc $ocx $ocy 90 '#FFFFFF' 200 460 0.5 1.2 0.8 2
    Fx-Ring $fxc $ocx $ocy 90 $acc 260 420 0.5 1.15 0.5 1.2
    Fx-Burst $fxc $ocx $ocy 10 @($acc, '#FFFFFF') 230 44 420
    $orbHider.Start()
    # ...and the card blooms out of that spot: springs up from small, sharpening from a blur
    $window.Show(); [void]$window.Activate()
    Set-ZoomCenter
    $rb = New-Object Windows.Media.Effects.BlurEffect; $rb.Radius = 14; $rb.RenderingBias = 'Performance'
    $UI.WinGrid.Effect = $rb
    $MainZoom.BeginAnimation($ZoomSX, $null); $MainZoom.BeginAnimation($ZoomSY, $null)
    Keys $MainZoom $ZoomSX @(@(0, 0.18), @(200, 0.18, 'Linear'), @(680, 1, 'Back'))
    Keys $MainZoom $ZoomSY @(@(0, 0.18), @(200, 0.18, 'Linear'), @(680, 1, 'Back'))
    Keys $rb ([Windows.Media.Effects.BlurEffect]::RadiusProperty) @(@(0, 14), @(200, 14, 'Linear'), @(560, 0, 'Out'))
    Keys $UI.WinGrid $OP @(@(0, 0), @(200, 0, 'Linear'), @(380, 1, 'Soft'))
    $mainFxDone.Interval = [TimeSpan]::FromMilliseconds(620); $mainFxDone.Start()
    if ($ReopenBig) { $script:ReopenBig = $false; $reopenBigT.Start() }
    Queue-Save
}
$ReopenBig = $false
$reopenBigT = New-Object Windows.Threading.DispatcherTimer
$reopenBigT.Interval = [TimeSpan]::FromMilliseconds(700)
$reopenBigT.Add_Tick({ $reopenBigT.Stop(); try { if (-not $BigEq -and -not $MiniOn) { Open-BigEq } } catch { Big-Fail $_ } })
# Windows' own minimize (taskbar, Win+D, Win+Down) and maximize: come back with exactly the same size and spot,
# full EQ included. A widget never goes full screen, so "maximize" just restores it.
$PreMin = $null
$window.Add_StateChanged({ try {
    if ($window.WindowState -eq 'Minimized') { return }
    if ($window.WindowState -eq 'Maximized') { $window.WindowState = 'Normal' }
    if ($PreMin) {
        $pm = $PreMin; $script:PreMin = $null
        $window.Width = $pm.W; $window.Left = $pm.L; $window.Top = $pm.T
        if ($pm.Big -and -not $BigEq) { $reopenBigT.Start() }
    }
} catch {} })
$preMinWatch = New-Object Windows.Threading.DispatcherTimer
$preMinWatch.Interval = [TimeSpan]::FromMilliseconds(400)
$preMinWatch.Add_Tick({ try { if ($window.WindowState -eq 'Normal' -and $window.IsVisible) { $script:LastGeo = @{ L = $window.Left; T = $window.Top; W = $window.Width; Big = [bool]$BigEq } } elseif ($window.WindowState -eq 'Minimized' -and -not $PreMin -and $LastGeo) { $script:PreMin = $LastGeo } } catch {} })
$preMinWatch.Start()
$LastGeo = $null
$OrbLy = @{ Text = ''; Flip = $false }
function Update-OrbLyric([bool]$redo) {
    if (-not $OrbUI) { return }
    $show = ($MiniOn -and $S.Lyrics -and $S.OrbLyric -and $Ly.Shown)
    if (-not $show) { Anim $OrbUI.OrbLyric $OP 0 260 0 'Soft'; $OrbLy.Text = ''; return }
    Anim $OrbUI.OrbLyric $OP 1 260 0 'Soft'
    if ($OrbLy.Text -eq $Ly.Shown -and -not $redo) { return }
    $OrbLy.Text = $Ly.Shown
    if ($OrbLy.Flip) { $inTb = $OrbUI.OrbLyA; $inT = $OrbUI.OrbLyAY; $outTb = $OrbUI.OrbLyB; $outT = $OrbUI.OrbLyBY }
    else             { $inTb = $OrbUI.OrbLyB; $inT = $OrbUI.OrbLyBY; $outTb = $OrbUI.OrbLyA; $outT = $OrbUI.OrbLyAY }
    $OrbLy.Flip = -not $OrbLy.Flip
    $inTb.Text = $Ly.Shown
    $inTb.Foreground = Brush $(if ($Ly.Msg) { '#B9B6C4' } else { (Lyric-Colour) })
    $inTb.FontSize = $(if ($Ly.Msg) { 13 } else { 15.5 * [double]$S.LyricSize })
    Keys $inTb $OP @(@(0, 0), @(120, 0, 'Linear'), @(600, 1, 'Soft'))
    Keys $inT $TY @(@(0, 14), @(120, 14, 'Linear'), @(700, 0, 'Out'))
    Keys $outTb $OP @(@(0, $outTb.Opacity), @(380, 0, 'Soft'))
    Keys $outT $TY @(@(0, $outT.Y), @(480, -12, 'Out'))
}
$OrbWasPlaying = $null
# while a game is open and the widget is just the corner logo, freeze the logo's beat animation (static glow, no
# spin, no pulse). The pulsing glow is a GPU blur the game has to redraw every frame, which was dropping frames.
# Full animation returns the moment you open the widget or close the game.
$LogoCalm = $false
function Set-LogoCalm([bool]$c) {
    if ($c -eq $script:LogoCalm) { return }
    $script:LogoCalm = $c
    try {
        if ($c) {
            $beatTimer.Stop(); $ringCoast.Stop()
            if ($RingSpin.Clock -and $RingSpin.Ratio -ne 0) { $RingSpin.Clock.Controller.Pause(); $RingSpin.Speed = 0; $RingSpin.Ratio = 0 }
            $OrbUI.OrbGlow.BeginAnimation($OrbGlowP, $null); $OrbUI.OrbGlow.Opacity = $LogoGlowBase
            $OrbUI.OrbScale.BeginAnimation($OrbSX, $null); $OrbUI.OrbScale.BeginAnimation($OrbSY, $null)
            $OrbUI.OrbScale.ScaleX = 1; $OrbUI.OrbScale.ScaleY = 1
            $Beat.Fast = 0
        } elseif ($MiniOn -and $M.Playing) { $beatTimer.Start() }
    } catch {}
}
function Update-Orb {
    if (-not $MiniOn) { return }
    Set-LogoCalm ([bool]($GameLive -and $MiniOn))
    try { Set-OrbColour } catch {}
    $tip = $(if ($M.Title) { $M.Title + $(if ($M.Artist) { ' - ' + $M.Artist } else { '' }) } else { 'Unmusique' })
    if ($OrbUI.Orb.ToolTip) { $OrbUI.Orb.ToolTip = $null }   # no hover box on the minimized logo
    if ($OrbWasPlaying -ne [bool]$M.Playing) {
        $script:OrbWasPlaying = [bool]$M.Playing
        $OrbUI.OrbGlow.BeginAnimation($OrbGlowP, $null)
        if ($M.Playing) { $ringCoast.Stop(); if (-not $beatTimer.IsEnabled) { $beatTimer.Start() } } else {
            Anim $OrbUI.OrbGlow $OrbGlowP $LogoGlowBase 400; Anim $OrbUI.OrbBpm $OP 0 400
            $ringCoast.Start()
        }
    }
    if ($MiniOn -and $M.Playing -and -not $LogoCalm -and -not $beatTimer.IsEnabled) { $beatTimer.Start() }
}

# ---- the logo as a BPM visualizer: it reads the sound coming out of your speakers, finds the beats and hits on each one
# (zoom punch, shake, a little twist, red/cyan split, flash, glow and a ring), and shows the tempo underneath.
$Beat = @{ Fast = 0.0; Slow = 0.02; Last = [DateTime]::MinValue; Next = [DateTime]::MaxValue; LastHit = [DateTime]::MinValue; Amp = 0.6; Song = ''; Smooth = 0.0; Env = New-Object 'System.Collections.Generic.List[double[]]'; LastCalc = 0; Cand = 0.0; CandN = 0; Gaps = New-Object 'System.Collections.Generic.List[double]'; Bpm = 0.0; Side = 1 }
# The snake turns on the graphics card: one endless 0-360 animation whose speed is just dialed up and down
# (the per-frame redraw from code was what made it stutter)
$RingSpin = @{ Speed = 0.0; Ratio = -1.0; Clock = $null }
function Set-RingSpeed([double]$degPerSec) {
    if (-not $RingSpin.Clock) {
        $ra = New-Object Windows.Media.Animation.DoubleAnimation
        $ra.From = 0; $ra.To = 360; $ra.Duration = New-Object Windows.Duration([TimeSpan]::FromSeconds(10))
        $ra.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
        $RingSpin.Clock = $ra.CreateClock()
        $OrbUI.OrbRingRot.ApplyAnimationClock([Windows.Media.RotateTransform]::AngleProperty, $RingSpin.Clock)
        foreach ($pv in $LogoPrev.Values) { try { $pv.Ring.RenderTransform.ApplyAnimationClock([Windows.Media.RotateTransform]::AngleProperty, $RingSpin.Clock) } catch {} }
        $RingSpin.Ratio = 1.0
    }
    $ratio = [Math]::Max(0.0, $degPerSec / 36.0)
    if ($ratio -lt 0.01) {
        if ($RingSpin.Ratio -ne 0) { $RingSpin.Clock.Controller.Pause(); $RingSpin.Ratio = 0.0 }
        return
    }
    if ($RingSpin.Ratio -eq 0) { $RingSpin.Clock.Controller.Resume() }
    if ([Math]::Abs($ratio - $RingSpin.Ratio) -gt [Math]::Max(0.02, $RingSpin.Ratio * 0.03)) { $RingSpin.Clock.Controller.SpeedRatio = $ratio; $RingSpin.Ratio = $ratio }
}
# after a pause the snake slows down over about a second instead of stopping dead
$ringCoast = New-Object Windows.Threading.DispatcherTimer
$ringCoast.Interval = [TimeSpan]::FromMilliseconds(60)
$ringCoast.Add_Tick({ try {
    $RingSpin.Speed = $RingSpin.Speed * 0.82
    if ($RingSpin.Speed -lt 0.5) { $RingSpin.Speed = 0; $ringCoast.Stop() }
    if ($RingSpin.Clock) { Set-RingSpeed $RingSpin.Speed }
} catch { $ringCoast.Stop() } })
$beatTimer = New-Object Windows.Threading.DispatcherTimer
$beatTimer.Interval = [TimeSpan]::FromMilliseconds(30)
$beatTimer.Add_Tick({
    try {
        if (-not $MiniOn -or -not $OrbWin.IsVisible -or -not $M.Playing) {
            $Beat.Fast = 0; if (-not $MiniOn -or -not $M.Playing) { $beatTimer.Stop() }; return
        }
        $pk = Out-Peak
        $Beat.Fast = [Math]::Max($pk, $Beat.Fast * 0.8)
        $Beat.Slow = $Beat.Slow * 0.965 + $pk * 0.035
        # the glow breathes with the loudness all the time
        $OrbUI.OrbGlow.Opacity = [Math]::Min(1.0, $LogoGlowBase * (0.75 + $Beat.Fast * 0.5))
        # Ciao: the snake turns round the symbol, about one turn every 16 beats, surging a little with the loud parts
        if ($OrbUI.OrbRing.Visibility -eq 'Visible') {
            $want = $(if ($Beat.Bpm -gt 0) { $Beat.Bpm } else { 110.0 }) * 0.375 * (0.8 + [Math]::Min(0.6, $Beat.Fast * 0.7))
            $RingSpin.Speed = $RingSpin.Speed + ($want - $RingSpin.Speed) * 0.08
            Set-RingSpeed $RingSpin.Speed
        }
        $now = [DateTime]::Now
        $since = ($now - $Beat.Last).TotalMilliseconds
        # record the loudness over time; the tempo is worked out from it every 1.5 s
        $tick = [Environment]::TickCount
        $Beat.Env.Add([double[]]@($tick, $pk))
        while ($Beat.Env.Count -gt 0 -and ($tick - $Beat.Env[0][0]) -gt 9000) { $Beat.Env.RemoveAt(0) }
        if (($tick - $Beat.LastCalc) -gt 2500) { $Beat.LastCalc = $tick; Update-Tempo }
        if ($pk -gt 0.05 -and $pk -gt ($Beat.Slow * 1.4 + 0.02) -and $since -gt 230) {
            $Beat.Amp = [Math]::Min(1.0, ($pk - $Beat.Slow) / ($Beat.Slow + 0.06))
            $Beat.Last = $now
            # Tempo mode: a detected beat never adds an extra pulse; it only nudges the steady pulse into line with the song
            if ($S.PulseMode -ne 'music' -and $Beat.Bpm -gt 0 -and $Beat.Next -ne [DateTime]::MaxValue) {
                $per = 60000.0 / $Beat.Bpm
                $err = ($now - $Beat.Next).TotalMilliseconds
                while ($err -gt $per / 2) { $err -= $per }
                while ($err -lt -$per / 2) { $err += $per }
                if ([Math]::Abs($err) -lt $per * 0.25) { $Beat.Next = $Beat.Next.AddMilliseconds($err * 0.2) }
            }
        } elseif ($since -gt 3500 -and $Beat.Gaps.Count) {
            $Beat.Gaps.Clear()      # a quiet part: start a fresh tempo reading next time, but keep pulsing at the last tempo
        }
        # a new song: read its tempo fresh
        if ($Beat.Song -ne $M.Key) { $Beat.Song = $M.Key; $Beat.Gaps.Clear(); $Beat.Env.Clear(); $Beat.Cand = 0; $Beat.CandN = 0 }
        if ($S.PulseMode -eq 'music') {
            # Music mode: the logo swells and settles with the sound itself (quick to rise, slow to fall, so it's smooth)
            $lvl = [Math]::Max(0.0, $Beat.Fast - $Beat.Slow * 0.6)
            $Beat.Smooth = $Beat.Smooth + ($lvl - $Beat.Smooth) * $(if ($lvl -gt $Beat.Smooth) { 0.45 } else { 0.1 })
            if ($S.BeatSway) {
                $swell = 1 + [Math]::Min(0.14, $Beat.Smooth * 0.4)
                $OrbUI.OrbScale.BeginAnimation($OrbSX, $null); $OrbUI.OrbScale.BeginAnimation($OrbSY, $null)
                $OrbUI.OrbScale.ScaleX = $swell; $OrbUI.OrbScale.ScaleY = $swell
            }
        } else {
            # Tempo mode: exactly one pulse per beat, evenly spaced, at the song's BPM (120 until it's worked out)
            $per2 = 60000.0 / $(if ($Beat.Bpm -gt 0) { $Beat.Bpm } else { 120.0 })
            if ($Beat.Next -eq [DateTime]::MaxValue -or $Beat.Next -lt $now.AddMilliseconds(-$per2 * 2)) { $Beat.Next = $now }
            if ($now -ge $Beat.Next) {
                $Beat.Next = $Beat.Next.AddMilliseconds($per2)
                if ($Beat.Next -lt $now) { $Beat.Next = $now.AddMilliseconds($per2) }
                $Beat.Amp = [Math]::Max(0.45, [Math]::Min(1.0, $Beat.Fast * 1.5))
                $Beat.LastHit = $now
                Orb-Hit
            }
        }
    } catch {}
})
# Tempo from the last ~8 seconds of loudness: turn it into "how much louder did it just get" (onsets), then find the
# beat spacing that repeats most strongly (autocorrelation). That's far steadier than timing single loud peaks.
function Update-Tempo {
    $env0 = $Beat.Env
    if ($env0.Count -lt 60) { return }
    $fps = 40.0; $step = 1000.0 / $fps
    $t0 = $env0[0][0]; $t1 = $env0[$env0.Count - 1][0]
    if (($t1 - $t0) -lt 6000) { return }                       # need at least 6 s of music
    $n = [int](($t1 - $t0) / $step)
    # 1) even 25 ms steps (the loudest reading in each step)
    $x = New-Object double[] $n
    $j = 0; $last = 0.0
    for ($i = 0; $i -lt $n; $i++) {
        $edge = $t0 + ($i + 1) * $step; $mx = -1.0
        while ($j -lt $env0.Count -and $env0[$j][0] -lt $edge) { if ($env0[$j][1] -gt $mx) { $mx = $env0[$j][1] }; $j++ }
        if ($mx -lt 0) { $mx = $last }
        $x[$i] = $mx; $last = $mx
    }
    # 2) onsets: how far each step jumps above the recent average
    $o = New-Object double[] $n; $sum = 0.0
    for ($i = 3; $i -lt $n; $i++) {
        $avg = ($x[$i - 1] + $x[$i - 2] + $x[$i - 3]) / 3.0
        $v = $x[$i] - $avg; if ($v -lt 0) { $v = 0 }
        $o[$i] = $v; $sum += $v
    }
    if ($sum -le 0.0001) { return }
    $mean = $sum / $n
    for ($i = 0; $i -lt $n; $i++) { $o[$i] -= $mean }
    # 3) which spacing (70-180 BPM) lines the onsets up best; a slight lean toward ~120 stops double/half-time mistakes
    $lagMin = [int][Math]::Floor($fps * 60 / 180); $lagMax = [int][Math]::Ceiling($fps * 60 / 70)
    $scores = @{}
    $best = -1; $bestScore = -1e9
    for ($lag = $lagMin; $lag -le $lagMax; $lag++) {
        $r = 0.0
        for ($i = $lag; $i -lt $n; $i++) { $r += $o[$i] * $o[$i - $lag] }
        $r = $r / ($n - $lag)
        $bpmL = $fps * 60 / $lag
        $lean = [Math]::Exp(-0.5 * [Math]::Pow([Math]::Log($bpmL / 120.0, 2) / 1.0, 2))
        $sc = $r * (0.75 + 0.25 * $lean)
        $scores[$lag] = $sc
        if ($sc -gt $bestScore) { $bestScore = $sc; $best = $lag }
    }
    if ($best -lt 0 -or $bestScore -le 0) { return }
    # half-time check: if the beat at double speed lines up nearly as well, the song really is that fast
    if (($fps * 60 / $best * 2) -le 185) {
        $hl = [int][Math]::Round($best / 2.0); $hb = -1; $hs = -1e9
        foreach ($lag in ($hl - 1), $hl, ($hl + 1)) {
            if ($lag -lt 4) { continue }
            $r = 0.0
            for ($i = $lag; $i -lt $n; $i++) { $r += $o[$i] * $o[$i - $lag] }
            $r = $r / ($n - $lag); $scores[$lag] = $r
            if ($r -gt $hs) { $hs = $r; $hb = $lag }
        }
        if ($hb -gt 0 -and $hs -ge 0.55 * $bestScore) { $best = $hb; $bestScore = $hs }
    }
    # 4) sharpen between whole steps
    $lagF = [double]$best
    if ($scores.ContainsKey($best - 1) -and $scores.ContainsKey($best + 1)) {
        $a1 = $scores[$best - 1]; $b1 = $scores[$best]; $c1 = $scores[$best + 1]
        $den = $a1 - 2 * $b1 + $c1
        if ([Math]::Abs($den) -gt 1e-12) { $lagF = $best + [Math]::Max(-0.5, [Math]::Min(0.5, 0.5 * ($a1 - $c1) / $den)) }
    }
    $raw = $fps * 60 / $lagF
    # 5) settle: small changes glide in; a big change has to show up twice in a row before it's believed
    if ($Beat.Bpm -le 0) { $Beat.Bpm = $raw }
    elseif ([Math]::Abs($raw - $Beat.Bpm) / $Beat.Bpm -lt 0.06) { $Beat.Bpm = $Beat.Bpm * 0.6 + $raw * 0.4; $Beat.CandN = 0 }
    else {
        if ($Beat.Cand -gt 0 -and [Math]::Abs($raw - $Beat.Cand) / $Beat.Cand -lt 0.06) { $Beat.CandN++ } else { $Beat.Cand = $raw; $Beat.CandN = 1 }
        if ($Beat.CandN -ge 2) { $Beat.Bpm = $raw; $Beat.CandN = 0 }
    }
    if ($S.ShowBpm) {
        $OrbUI.OrbBpm.Visibility = 'Visible'
        $OrbUI.OrbBpm.Text = ([string][Math]::Round($Beat.Bpm)) + ' BPM'
        if ($OrbUI.OrbBpm.Opacity -lt 0.7) { Anim $OrbUI.OrbBpm $OP 0.85 300 }
    }
}
function Orb-HitStrong([double]$hit) {
    $amp = 0.45 + 0.55 * $hit
    $Beat.Side = -$Beat.Side
    $sxP = [Windows.Media.ScaleTransform]::ScaleXProperty; $syP = [Windows.Media.ScaleTransform]::ScaleYProperty
    Keys $OrbUI.OrbScale $sxP @(@(0, (1 + 0.2 * $amp)), @(260, 1, 'Out'))
    Keys $OrbUI.OrbScale $syP @(@(0, (1 + 0.2 * $amp)), @(260, 1, 'Out'))
    $sh = 4 * $amp * $Beat.Side
    Keys $OrbUI.OrbShake $TX @(@(0, $sh), @(40, (-$sh * 0.7), 'Linear'), @(85, ($sh * 0.4), 'Linear'), @(150, 0, 'Out'))
    Keys $OrbUI.OrbShake $TY @(@(0, (-$sh * 0.5)), @(50, ($sh * 0.35), 'Linear'), @(150, 0, 'Out'))
    Keys $OrbUI.OrbLogoRot ([Windows.Media.RotateTransform]::AngleProperty) @(@(0, (9 * $amp * $Beat.Side)), @(240, 0, 'Out'))
    Keys $OrbUI.OrbRedX $TX @(@(0, (-7 * $amp)), @(220, 0, 'Out'))
    Keys $OrbUI.OrbCyanX $TX @(@(0, (7 * $amp)), @(220, 0, 'Out'))
    Keys $OrbUI.OrbRed $OP @(@(0, (0.85 * $amp)), @(220, 0, 'Soft'))
    Keys $OrbUI.OrbCyan $OP @(@(0, (0.85 * $amp)), @(220, 0, 'Soft'))
    Keys $OrbUI.OrbFlash $OP @(@(0, (0.35 * $amp)), @(180, 0, 'Soft'))
    if ($hit -gt 0.35) {
        $fxc = $OrbUI.OrbFx
        while ($fxc.Children.Count -gt 10) { $fxc.Children.RemoveAt(0) }
        Fx-Ring $fxc $ORB_HC 56 84 (Get-Vivid (Col $(if ($M.AlbumHex) { $M.AlbumHex } else { Acc }))).ToString() 0 420 0.9 1.5 (0.7 * $amp) 1.8
    }
}
function Orb-Hit {
    if (-not $S.BeatSway) { return }
    if ($S.BeatFx) { Orb-HitStrong ([double]$Beat.Amp); return }
    # just a slight nudge on the beat: a small pulse and a gentle sway
    $Beat.Side = -$Beat.Side
    $sxP = [Windows.Media.ScaleTransform]::ScaleXProperty; $syP = [Windows.Media.ScaleTransform]::ScaleYProperty
    Keys $OrbUI.OrbScale $sxP @(@(0, 1.05), @(320, 1, 'Out'))
    Keys $OrbUI.OrbScale $syP @(@(0, 1.05), @(320, 1, 'Out'))
    $sh = 1.6 * $Beat.Side
    Keys $OrbUI.OrbShake $TX @(@(0, $sh), @(110, (-$sh * 0.5), 'Soft'), @(260, 0, 'Soft'))
}
# auto-hide while a game or video runs fullscreen in front, bring it back after
$FsHidden = $false
function Fs-Restore {
    if (-not $FsHidden) { return }
    $script:FsHidden = $false
    try { if ($MiniOn) { if ($OrbWin) { $OrbWin.Show() } } else { $window.Show() } } catch {}
}
$fsTimer = New-Object Windows.Threading.DispatcherTimer
$fsTimer.Interval = [TimeSpan]::FromMilliseconds(700)
$fsTimer.Add_Tick({ try {
    if (-not $S.HideFullscreen) { Fs-Restore; return }
    if ($IntroOn) { return }
    $fs = $false; try { $fs = [bool][UmMirror]::ForegroundFullscreen() } catch {}
    if ($fs -and -not $FsHidden) {
        $script:FsHidden = $true
        try { $window.Hide() } catch {}
        try { if ($OrbWin) { $OrbWin.Hide() } } catch {}
    } elseif (-not $fs) { Fs-Restore }
} catch {} })
$fsTimer.Start()
$orbPulse = New-Object Windows.Threading.DispatcherTimer
$orbPulse.Interval = [TimeSpan]::FromMilliseconds(500)
$orbPulse.Add_Tick({ try { Update-Orb } catch {} })
$orbPulse.Start()

# drag to move; a click without moving brings the widget back
$OrbUI.Orb.Add_MouseEnter({ Pop-Orb $OrbUI.OrbScale.ScaleX 1.08 220 })
$OrbUI.Orb.Add_MouseLeave({ Pop-Orb $OrbUI.OrbScale.ScaleX 1 220 })
$OrbUI.Orb.Add_MouseLeftButtonDown({ param($src, $e)
    $startL = $OrbWin.Left; $startT = $OrbWin.Top
    try { $OrbWin.DragMove() } catch {}
    if ([Math]::Abs($OrbWin.Left - $startL) + [Math]::Abs($OrbWin.Top - $startT) -lt 4) { Restore-FromLogo }
    else {
        # you moved the logo: that's its new home, and where the widget will open from next time
        try { Clamp-Orb } catch {}
        Update-OrbSide
        Set-LogoHome (Logo-Center)
        Queue-Save
    }
    $e.Handled = $true })
$OrbWin.Add_PreviewMouseWheel({ param($src, $e)
    if ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) {
        Set-LogoScale ([double]$S.LogoScale + $(if ($e.Delta -gt 0) { 0.08 } else { -0.08 }))
        $e.Handled = $true } })
# the logo has its own size, separate from the widget
# lyrics beside the logo go on whichever side isn't against the screen edge (Settings > Logo lyrics side)
# put the lyric on a side of the logo; the symbol stays exactly where it is on screen
function Set-OrbPos([string]$pos) {
    $ko = [double]$S.LogoScale
    $ox = $OrbWin.Left + (Orb-OffX $ko); $oy = $OrbWin.Top + (Orb-OffY $ko)
    Apply-OrbLayout (Compute-OrbLayout $pos $ko)
    $OrbWin.Left = $ox - (Orb-OffX $ko); $OrbWin.Top = $oy - (Orb-OffY $ko)
}
# keeps the whole logo on its display, with room for it to pulse and glow (bigger styles and sizes went off the edge)
function Clamp-Orb {
    $ko = [double]$S.LogoScale
    $cx = $OrbWin.Left + (Orb-OffX $ko); $cy = $OrbWin.Top + (Orb-OffY $ko)
    $wa0 = Get-AreaAt $cx $cy
    $rr = 56 * $ko
    $nx = [Math]::Max($wa0.Left + $rr, [Math]::Min($cx, $wa0.Right - $rr))
    $ny = [Math]::Max($wa0.Top + $rr, [Math]::Min($cy, $wa0.Bottom - $rr))
    if ([Math]::Abs($nx - $cx) -gt 0.5 -or [Math]::Abs($ny - $cy) -gt 0.5) { $OrbWin.Left += ($nx - $cx); $OrbWin.Top += ($ny - $cy) }
}
# Auto: beside the logo, on whichever side isn't against the edge of the screen
function Update-OrbSide {
    try { Clamp-Orb } catch {}
    $want = [string]$S.LogoLyricSide
    if ($want -in 'left', 'right', 'above', 'below') { Set-OrbPos $want; return }
    $ko = [double]$S.LogoScale
    $ocx = $OrbWin.Left + (Orb-OffX $ko); $ocy = $OrbWin.Top + (Orb-OffY $ko)
    $wa0 = Get-AreaAt $ocx $ocy
    $need = $ORB_LY + 40
    $pos = $OrbL.Pos; if ($pos -notin 'left', 'right') { $pos = 'left' }
    if (($ocx - $wa0.Left) -lt $need -and ($wa0.Right - $ocx) -ge $need) { $pos = 'right' }
    elseif (($wa0.Right - $ocx) -lt $need -and ($ocx - $wa0.Left) -ge $need) { $pos = 'left' }
    Set-OrbPos $pos
}
function Size-Orb {
    $ko = [double]$S.LogoScale
    $OrbScaleT.ScaleX = $ko; $OrbScaleT.ScaleY = $ko
    Apply-OrbLayout (Compute-OrbLayout $OrbL.Pos $ko)
}
function Set-LogoScale([double]$v) {
    $v = [Math]::Round([Math]::Min(2.2, [Math]::Max(0.5, $v)), 2)
    $old = [double]$S.LogoScale
    # grow / shrink around the logo's centre so it stays where you put it
    $cx = $OrbWin.Left + (Orb-OffX $old); $cy = $OrbWin.Top + (Orb-OffY $old)
    $S.LogoScale = $v
    Size-Orb
    if ($MiniOn) {
        $OrbWin.Left = $cx - (Orb-OffX $v); $OrbWin.Top = $cy - (Orb-OffY $v); Update-OrbSide
        Set-LogoHome (Logo-Center)
    }
    Queue-Save
}
$UI.MiniBtn.Add_Click({ Minimize-ToLogo })

$window.Add_Closed({
    Release-SingleInstance
    try { $SessSync.Stop = $true } catch {}
    try { if ($RouteOk) { Restore-Default; [UmR]::StopAll(); [UmEngineLink]::Close() } } catch {}
    try { Update-SpareMutes -ReleaseAll } catch {}
    try { if ($BigEq) { Close-BigEq -Instant } } catch {}
    try { $orbPulse.Stop(); $OrbWin.Close() } catch {}

    try { if ($VideoOk -and [UmMirror]::Hidden) { [UmMirror]::ShowBrowser() } } catch {}
    try { Set-BrowserMuted $false } catch {}
    try { $saveTimer.Stop(); Save-All } catch {}
    if ($Tray.Icon) { $Tray.Icon.Visible = $false; $Tray.Icon.Dispose() }
    [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
})

# ------------------------------------------------------------------ auto-update (github.com/xarp-unmusique/unmusique)
# Checks shortly after start and every few hours. New files are downloaded, checked against their SHA-256
# from version.json, copied in, and Unmusique restarts itself.
$AppVersion = '1.31.3'
# <notes> (filled in from notes.txt when a version is published)
$AppNotes = @'
Reverted the frosted-glass blur that was painting a dark box around the widget on some PCs and could stop it opening from the logo - glass is now a clean see-through tint again. Added a Widget opacity setting (Look). Buttons now go glass too when the widget is on the Frosted glass look.
'@
# </notes>
$UpdBase = 'https://raw.githubusercontent.com/xarp-unmusique/unmusique/main'
$Upd = [hashtable]::Synchronized(@{ Busy = $false; Ready = $false; Version = ''; Notes = ''; Tags = @(); Staged = $null; Error = ''; Prompted = '' })
function Start-UpdateCheck {
    if ($Upd.Busy -or $Upd.Ready) { return }
    $Upd.Busy = $true
    $ups = [powershell]::Create()
    [void]$ups.AddScript({
        param($base, $cur, $dirApp, $updSync)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $wc = New-Object Net.WebClient
            $wc.Headers['User-Agent'] = 'Unmusique-updater'
            # pin to the newest commit so GitHub's few-minute cache can't hand back an old version
            try {
                $wc.Headers['Accept'] = 'application/vnd.github.sha'
                $sha = $wc.DownloadString('https://api.github.com/repos/xarp-unmusique/unmusique/commits/main').Trim()
                if ($sha -match '^[0-9a-f]{40}$') { $base = 'https://raw.githubusercontent.com/xarp-unmusique/unmusique/' + $sha }
            } catch {}
            $wc.Headers.Remove('Accept')
            $man = $wc.DownloadString($base + '/version.json?t=' + [DateTime]::UtcNow.Ticks) | ConvertFrom-Json
            if ([version][string]$man.version -le [version]$cur) { $updSync.Busy = $false; return }
            $stage = Join-Path $env:TEMP ('unmusique-update-' + [string]$man.version)
            New-Item -ItemType Directory -Force -Path $stage | Out-Null
            $files = @()
            foreach ($prop in $man.files.PSObject.Properties) {
                $name = [string]$prop.Name; $want = ([string]$prop.Value).ToLowerInvariant()
                if ($name -match '[\\/:]' -or $name -match '\.\.') { continue }     # plain file names only
                $local = Join-Path $dirApp $name
                if ((Test-Path $local) -and ((Get-FileHash -Algorithm SHA256 -Path $local).Hash.ToLowerInvariant() -eq $want)) { continue }
                $dst = Join-Path $stage $name
                $wc.DownloadFile($base + '/app/' + [Uri]::EscapeDataString($name) + '?t=' + [DateTime]::UtcNow.Ticks, $dst)
                if ((Get-FileHash -Algorithm SHA256 -Path $dst).Hash.ToLowerInvariant() -ne $want) { throw ('download check failed for ' + $name) }
                $files += $name
            }
            $updSync.Staged = @{ Dir = $stage; Files = $files }
            $updSync.Version = [string]$man.version
            $updSync.Notes = [string]$man.notes
            $updSync.Tags = @($man.tags | ForEach-Object { [string]$_ })
            $updSync.Ready = $true
        } catch { $updSync.Error = $_.Exception.Message }
        $updSync.Busy = $false
    }).AddArgument($UpdBase).AddArgument($AppVersion).AddArgument($AppDir).AddArgument($Upd)
    [void]$ups.BeginInvoke()
}
function Apply-Update {
    $st = $Upd.Staged
    $Upd.Ready = $false
    if (-not $st -or @($st.Files).Count -eq 0) { return $false }
    try {
        foreach ($f in $st.Files) { Copy-Item -Path (Join-Path $st.Dir $f) -Destination (Join-Path $AppDir $f) -Force }
        Write-Log 'update' ('updated ' + $AppVersion + ' -> ' + $Upd.Version + ': ' + ($st.Files -join ', '))
    } catch { Write-Log 'update' ('failed: ' + $_.Exception.Message); return $false }
    try { $saveTimer.Stop(); Save-All } catch {}      # your settings stay in AppData\Unmusique and carry over
    $updRestart = New-Object Windows.Threading.DispatcherTimer
    $updRestart.Interval = [TimeSpan]::FromMilliseconds(1600)
    $updRestart.Add_Tick({ param($src, $e) $src.Stop()
        Release-SingleInstance
        try {
            if (Test-Path $ExePath) { Start-Process -FilePath $ExePath -WorkingDirectory $AppDir }
            else { Start-Process -FilePath (Join-Path $env:WINDIR 'System32\wscript.exe') -ArgumentList ('"' + (Join-Path $AppDir 'Unmusique.vbs') + '"') }
        } catch {}
        $window.Close() })
    $updRestart.Start()
    return $true
}

$LastVerPath = Join-Path $DataDir 'last-version.txt'
$JustUpdated = $false
# ---- updates live in a small pill at the bottom of the card, in place of the credit line.
#   red  = an update is ready: "Restart to update to 1.x" (the symbol glows red; click to install and restart)
#   blue = it just updated:    "Updated to 1.x · What's new" (click to read the changes)
# While the card is folded, a matching red / blue dot sits on the pill's artwork.
$UpdState = ''
$UpdLook = @{
    ready = @{ Hot = '#FF3B4E'; Bg = '#26FF3B4E'; Bd = '#66FF3B4E'; Fg = '#FFD0D5' }
    done  = @{ Hot = '#3B8EFF'; Bg = '#263B8EFF'; Bd = '#663B8EFF'; Fg = '#D2E6FF' }
    reboot = @{ Hot = '#FF9F43'; Bg = '#26FF9F43'; Bd = '#66FF9F43'; Fg = '#FFE2C4' }
}
if ($markBmp) { foreach ($mk in $UI.UpdMark, $UI.NewsMark, $UI.AppEqMark, $UI.AppEqPillMark) { $mb0 = New-Object Windows.Media.ImageBrush $markBmp; $mb0.Stretch = 'Uniform'; $mk.OpacityMask = $mb0 } }
function Show-UpdatePill([string]$mode) {
    $script:UpdState = $mode
    $lk = $UpdLook[$mode]
    $UI.UpdPill.Background = Brush $lk.Bg; $UI.UpdPill.BorderBrush = Brush $lk.Bd; $UI.UpdPill.Foreground = Brush $lk.Fg
    $UI.UpdMarkFill.Color = Col $lk.Hot; $UI.UpdMarkGlow.Color = Col $lk.Hot
    $UI.UpdDot.Fill = Brush $lk.Hot; $UI.UpdDotGlow.Color = Col $lk.Hot
    $UI.UpdPill.IsEnabled = $true
    $UI.UpdMarkRot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null); $UI.UpdMarkRot.Angle = 0
    if ($mode -eq 'reboot') {
        $UI.UpdPillText.Text = 'Restart your PC to finish your channels'
        $UI.UpdPill.ToolTip = 'Your new audio cables only switch on after a restart. Unmusique sets up Game, Chat, Spotify, Browser and Mic by itself when you''re back.'
    } elseif ($mode -eq 'ready') {
        $UI.UpdPillText.Text = 'Restart to update to ' + $Upd.Version
        $tg = @($Upd.Tags | Where-Object { $_ })
        $UI.UpdPill.ToolTip = $(if ($tg.Count) { ($tg -join '  ·  ') + '. Your settings carry over.' } else { 'Your settings carry over.' })
    } else {
        $UI.UpdPillText.Text = 'Updated to ' + $AppVersion + '  ·  What''s new'
        $UI.UpdPill.ToolTip = 'See what changed in this version'
        $updDoneTimer.Stop(); $updDoneTimer.Start()
    }
    # the credit steps aside, the pill rises into its place
    Keys $UI.CreditRow $OP @(@(0, $UI.CreditRow.Opacity), @(220, 0, 'Soft'))
    Keys $UI.CreditY $TY @(@(0, 0), @(260, -6, 'Out'))
    $UI.CreditRow.IsHitTestVisible = $false
    $UI.UpdPill.Visibility = 'Visible'
    Keys $UI.UpdPill $OP @(@(0, 0), @(160, 0, 'Linear'), @(460, 1, 'Soft'))
    Keys $UI.UpdPillY $TY @(@(0, 8), @(160, 8, 'Linear'), @(560, 0, 'Back'))
    # the symbol breathes in its colour
    $gp = New-Object Windows.Media.Animation.DoubleAnimation
    $gp.From = 5; $gp.To = 14; $gp.AutoReverse = $true; $gp.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $gp.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(1100)); $gp.EasingFunction = New-Ease 'Soft'
    $UI.UpdMarkGlow.BeginAnimation([Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $gp)
    # and the dot on the folded pill, pulsing gently
    $UI.UpdDot.Visibility = 'Visible'
    $dp = New-Object Windows.Media.Animation.DoubleAnimation
    $dp.From = 0.55; $dp.To = 1; $dp.AutoReverse = $true; $dp.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $dp.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds(1100)); $dp.EasingFunction = New-Ease 'Soft'
    $UI.UpdDot.BeginAnimation($OP, $dp)
}
function Hide-UpdatePill {
    $script:UpdState = ''
    $updDoneTimer.Stop()
    Keys $UI.UpdPill $OP @(@(0, $UI.UpdPill.Opacity), @(220, 0, 'Soft'))
    Keys $UI.UpdPillY $TY @(@(0, 0), @(260, 6, 'Out'))
    $UI.UpdDot.BeginAnimation($OP, $null); $UI.UpdDot.Visibility = 'Collapsed'
    $UI.CreditRow.IsHitTestVisible = $true
    Keys $UI.CreditRow $OP @(@(0, 0), @(200, 0, 'Linear'), @(480, 1, 'Soft'))
    Keys $UI.CreditY $TY @(@(0, 6), @(200, 6, 'Linear'), @(520, 0, 'Out'))
    $updPillGone.Stop(); $updPillGone.Start()
}
$CardArm = $false
$cardArmTimer = New-Object Windows.Threading.DispatcherTimer
$cardArmTimer.Interval = [TimeSpan]::FromSeconds(6)
$cardArmTimer.Add_Tick({ $cardArmTimer.Stop(); if ($CardArm) { $script:CardArm = $false; if ($S.View -eq 'AppEq') { Refresh-PerApp } } })
$rebootArm = New-Object Windows.Threading.DispatcherTimer
$rebootArm.Interval = [TimeSpan]::FromSeconds(6)
$rebootArm.Add_Tick({ $rebootArm.Stop(); if ($UpdState -eq 'rebootarm') { Show-UpdatePill 'reboot' } })
$restartCheck = New-Object Windows.Threading.DispatcherTimer
$restartCheck.Interval = [TimeSpan]::FromSeconds(20)
$restartCheck.Add_Tick({ try { Check-RestartNeeded } catch {} })
$restartCheck.Start()
$updPillGone = New-Object Windows.Threading.DispatcherTimer
$updPillGone.Interval = [TimeSpan]::FromMilliseconds(300)
$updPillGone.Add_Tick({ $updPillGone.Stop(); if (-not $UpdState) { $UI.UpdPill.Visibility = 'Collapsed' } })
# the blue "updated" pill tidies itself away after a minute if you don't open it
$updDoneTimer = New-Object Windows.Threading.DispatcherTimer
$updDoneTimer.Interval = [TimeSpan]::FromSeconds(60)
$updDoneTimer.Add_Tick({ $updDoneTimer.Stop(); if ($UpdState -eq 'done') { Hide-UpdatePill } })
$UI.UpdPill.Add_Click({
    if ($UpdState -eq 'done') { Hide-UpdatePill; Show-View 'News'; return }
    if ($UpdState -eq 'reboot') { $script:UpdState = 'rebootarm'; $UI.UpdPillText.Text = 'Save your work, then click again to restart'; $rebootArm.Stop(); $rebootArm.Start(); return }
    if ($UpdState -eq 'rebootarm') { $rebootArm.Stop(); $UI.UpdPillText.Text = 'Restarting...'; $UI.UpdPill.IsEnabled = $false; Restart-ForCables; return }
    if ($UpdState -ne 'ready') { return }
    # installing: the symbol spins while the new version goes in, then Unmusique restarts
    $script:UpdState = 'installing'
    $UI.UpdPill.IsEnabled = $false
    $UI.UpdPillText.Text = 'Updating...'
    Tween $UI.UpdMarkRot ([Windows.Media.RotateTransform]::AngleProperty) 0 360 900 0 'Linear' -Forever
    $UI.UpdPill.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Render)
    if (-not (Apply-Update)) {
        $UI.UpdMarkRot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
        $UI.UpdPillText.Text = "Couldn't update - click to try again"
        $UI.UpdPill.IsEnabled = $true; $script:UpdState = 'ready'
        $Upd.Ready = $true
    }
})
$UI.CreditName.Add_MouseEnter({ $UI.CreditName.Foreground = Brush '#FFFFFF' })
$UI.CreditName.Add_MouseLeave({ $UI.CreditName.Foreground = Brush '#9C99A8' })
$UI.CreditName.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; Open-Url $MakerUrl })
$UI.CreditName.ToolTip = 'Open xarp on Discord'
$UI.VersionTag.Text = 'v' + $AppVersion
$UI.LogsBtn.ToolTip = 'You''re on Unmusique v' + $AppVersion + '. Click for the logs of every change.'
$UI.LogsBtn.Add_MouseEnter({ $UI.VersionTag.Foreground = Brush '#C9C6D4'; $UI.LogsIcon.Foreground = Brush '#C9C6D4' })
$UI.LogsBtn.Add_MouseLeave({ $UI.VersionTag.Foreground = Brush '#4C4956'; $UI.LogsIcon.Foreground = Brush '#4C4956' })
$UI.LogsBtn.Add_MouseLeftButtonDown({ param($src, $e) $e.Handled = $true; $script:NewsMode = 'logs'; Show-View 'News' })
$UI.NewsBackBtn.Add_Click({ Show-View 'Player' })
# what's new: this version's notes, one line each, in blue
$NewsMode = ''
# Logs: every version and what changed in it, newest first (from changelog.json, which ships with each update)
function Build-Logs {
    $UI.NewsTitle.Text = 'Logs'
    $UI.NewsList.Children.Clear()
    $log = @()
    try { $log = @(Get-Content -Path (Join-Path $AppDir 'changelog.json') -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {}
    if (-not $log.Count) { $log = @([pscustomobject]@{ version = $AppVersion; date = ''; tags = ''; notes = @(([string]$AppNotes) -split "`r?`n" | Where-Object { $_.Trim() }) }) }
    $sub = New-Object Windows.Controls.TextBlock; $sub.Text = [string]$log.Count + ' versions, newest first'; $sub.Foreground = Brush '#77747F'; $sub.FontSize = 11
    $sub.Margin = New-Object Windows.Thickness(4, 0, 0, 10); [void]$UI.NewsList.Children.Add($sub)
    $vi = 0
    foreach ($en in $log) {
        $cur = ([string]$en.version -eq $AppVersion)
        $card = New-Object Windows.Controls.Border
        $card.CornerRadius = New-Object Windows.CornerRadius(14); $card.BorderThickness = New-Object Windows.Thickness(1)
        $card.Padding = New-Object Windows.Thickness(13, 9, 13, 9); $card.Margin = New-Object Windows.Thickness(0, 0, 0, 8)
        $card.Background = Brush $(if ($cur) { '#123B8EFF' } else { '#0EFFFFFF' }); $card.BorderBrush = Brush $(if ($cur) { '#283B8EFF' } else { '#12FFFFFF' })
        $inner = New-Object Windows.Controls.StackPanel; $card.Child = $inner
        $hd = New-Object Windows.Controls.Grid
        $vt = New-Object Windows.Controls.TextBlock; $vt.Text = 'v' + [string]$en.version + $(if ($cur) { '  ·  you''re on this' } else { '' })
        $vt.Foreground = Brush $(if ($cur) { '#DCE9FF' } else { '#ECECF2' }); $vt.FontSize = 13; $vt.FontWeight = [Windows.FontWeights]::Bold
        [void]$hd.Children.Add($vt)
        if ($en.date) {
            $dt = New-Object Windows.Controls.TextBlock; $dt.Foreground = Brush '#77747F'; $dt.FontSize = 10.5; $dt.HorizontalAlignment = 'Right'; $dt.VerticalAlignment = 'Center'
            try { $dt.Text = ([DateTime]::ParseExact([string]$en.date, 'yyyy-MM-dd', $inv)).ToString('MMM d, yyyy', $inv) } catch { $dt.Text = [string]$en.date }
            [void]$hd.Children.Add($dt)
        }
        [void]$inner.Children.Add($hd)
        if ($en.tags) { $tg = New-Object Windows.Controls.TextBlock; $tg.Text = [string]$en.tags; $tg.Foreground = Brush $(if ($cur) { '#5AA8FF' } else { '#8D8A98' }); $tg.FontSize = 10.5; $tg.FontWeight = [Windows.FontWeights]::SemiBold; $tg.Margin = New-Object Windows.Thickness(0, 1, 0, 2); [void]$inner.Children.Add($tg) }
        foreach ($ln in @($en.notes)) {
            $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 4, 0, 2)
            $dotN = New-Object Windows.Shapes.Ellipse; $dotN.Width = 5; $dotN.Height = 5; $dotN.Fill = Brush $(if ($cur) { '#5AA8FF' } else { '#5F5C69' })
            $dotN.VerticalAlignment = 'Top'; $dotN.HorizontalAlignment = 'Left'; $dotN.Margin = New-Object Windows.Thickness(0, 6, 0, 0)
            $nt = New-Object Windows.Controls.TextBlock; $nt.Text = [string]$ln; $nt.TextWrapping = 'Wrap'
            $nt.Foreground = Brush $(if ($cur) { '#DCE9FF' } else { '#B9B6C4' }); $nt.FontSize = 11.5; $nt.Margin = New-Object Windows.Thickness(13, 0, 0, 0)
            [void]$row.Children.Add($dotN); [void]$row.Children.Add($nt); [void]$inner.Children.Add($row)
        }
        if ($vi -lt 6) {
            $rt = New-Object Windows.Media.TranslateTransform 0, 8; $card.RenderTransform = $rt
            Keys $card $OP @(@(0, 0), @((80 + $vi * 60), 0, 'Linear'), @((360 + $vi * 60), 1, 'Soft'))
            Tween $rt $TY 8 0 380 (80 + $vi * 60) 'Out'
        }
        [void]$UI.NewsList.Children.Add($card); $vi++
    }
    [void]$UI.NewsList.Children.Add((New-Credit))
}
function Build-News {
    if ($NewsMode -eq 'logs') { $script:NewsMode = ''; Build-Logs; return }
    $UI.NewsTitle.Text = 'What''s new in ' + $AppVersion
    $UI.NewsList.Children.Clear()
    $card = New-Object Windows.Controls.Border
    $card.CornerRadius = New-Object Windows.CornerRadius(14); $card.Background = Brush '#123B8EFF'; $card.BorderBrush = Brush '#283B8EFF'
    $card.BorderThickness = New-Object Windows.Thickness(1); $card.Padding = New-Object Windows.Thickness(14, 8, 14, 8)
    $inner = New-Object Windows.Controls.StackPanel; $card.Child = $inner
    $lines = @(([string]$AppNotes) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $lines.Count) { $lines = @('Fixes and improvements') }
    $ni = 0
    foreach ($ln in $lines) {
        $row = New-Object Windows.Controls.Grid; $row.Margin = New-Object Windows.Thickness(0, 6, 0, 6)
        $dotN = New-Object Windows.Shapes.Ellipse; $dotN.Width = 6; $dotN.Height = 6; $dotN.Fill = Brush '#5AA8FF'
        $dotN.VerticalAlignment = 'Top'; $dotN.HorizontalAlignment = 'Left'; $dotN.Margin = New-Object Windows.Thickness(0, 6, 0, 0)
        $nt = New-Object Windows.Controls.TextBlock; $nt.Text = ($ln -replace '^[-\u2022]\s*', ''); $nt.TextWrapping = 'Wrap'
        $nt.Foreground = Brush '#DCE9FF'; $nt.FontSize = 12; $nt.Margin = New-Object Windows.Thickness(14, 0, 0, 0)
        [void]$row.Children.Add($dotN); [void]$row.Children.Add($nt)
        $rt = New-Object Windows.Media.TranslateTransform 0, 8; $row.RenderTransform = $rt
        Keys $row $OP @(@(0, 0), @((120 + $ni * 70), 0, 'Linear'), @((420 + $ni * 70), 1, 'Soft'))
        Tween $rt $TY 8 0 420 (120 + $ni * 70) 'Out'
        [void]$inner.Children.Add($row); $ni++
    }
    [void]$UI.NewsList.Children.Add($card)
    [void]$UI.NewsList.Children.Add((New-Credit))
}
try {
    if (Test-Path $LastVerPath) { $JustUpdated = ((Get-Content -Path $LastVerPath -Raw).Trim() -ne $AppVersion) }
    Set-Content -Path $LastVerPath -Value $AppVersion
} catch {}
$UpdTicks = 0
$updTimer = New-Object Windows.Threading.DispatcherTimer
$updTimer.Interval = [TimeSpan]::FromSeconds(5)
$updTimer.Add_Tick({
    $script:UpdTicks++
    if ($UpdTicks -eq 1 -and $JustUpdated) { Show-UpdatePill 'done' }
    if ($S.AutoUpdate -and ($UpdTicks -eq 3 -or ($UpdTicks % 360) -eq 0)) { Start-UpdateCheck }      # ~15 s after start, then every 30 min
    if ($Upd.Ready -and $Upd.Prompted -ne $Upd.Version) { $Upd.Prompted = $Upd.Version; Show-UpdatePill 'ready' }
})
$updTimer.Start()

# ------------------------------------------------------------------ opening animation
$introTimer = New-Object Windows.Threading.DispatcherTimer
$introTimer.Interval = [TimeSpan]::FromMilliseconds(2750)
$introTimer.Add_Tick({ $introTimer.Stop(); $UI.Splash.Visibility = 'Collapsed'; $UI.Fx.Children.Clear(); $mediaTimer.Start(); $volTimer.Start(); Update-FloatLyric -Force
    if ($S.Mini) { Minimize-ToLogo } })


try { Apply-AllSettings } catch {}
try { Apply-ButtonStyle } catch {}
$window.Add_ContentRendered({
    Apply-NativeIcon
    try {
        Save-All
        Draw-VolColour; Update-LyricsBtn; Update-ModeButtons; Set-PlayIcon; Update-Seg
        Poll-Media
        $frameTimer.Start()
        $UI.Splash.Visibility = 'Collapsed'; $UI.Shell.Opacity = 1; $UI.PillArtBox.Opacity = 1
        $introTimer.Interval = [TimeSpan]::FromMilliseconds(30); $introTimer.Start()
        if ($S.Intro) {
            # the widget stays hidden until the welcome has said hello and gone
            $UI.WinGrid.Opacity = 0; $UI.WinGrid.IsHitTestVisible = $false; $script:WelcomeHolding = $true
            $welcomeSafety.Start()
            try { Show-Welcome } catch { Write-Log 'welcome' $_.Exception.Message; Reveal-Widget }
        }
    } catch {
        $UI.Splash.Visibility = 'Collapsed'
        $UI.Shell.BeginAnimation($OP, $null); $UI.Shell.Opacity = 1; $UI.Shell.RenderTransform = $null
        $UI.PillArtBox.BeginAnimation($OP, $null); $UI.PillArtBox.Opacity = 1
        $mediaTimer.Start(); $frameTimer.Start()
        throw
    } })

$window.Show()
[Windows.Threading.Dispatcher]::Run()
