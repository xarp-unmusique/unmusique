#  Unmusique Setup - one-click installer
#  1. installs Unmusique for this Windows user (Start menu + desktop shortcut, normal uninstall entry)
#  2. downloads the official Equalizer APO 1.4.2 from SourceForge if it isn't installed yet
#  3. with one Windows permission prompt: installs Equalizer APO silently, lets you tick your
#     output device, and connects Unmusique to it

$ErrorActionPreference = 'Stop'
trap {
    $msg = ($_ | Out-String)
    try {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show("Unmusique Setup hit an error. Send this to Claude:`n`n$msg", 'Unmusique Setup') | Out-Null
    } catch {}
    exit 1
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.IO.Compression.FileSystem
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\Unmusique'
if (-not (Get-Variable -Name SetupPath -ErrorAction SilentlyContinue)) { $SetupPath = $null }
# the finished app shows up where the setup was (normally Downloads); fall back to Downloads itself
$Downloads = try { (New-Object -ComObject Shell.Application).Namespace('shell:Downloads').Self.Path } catch { Join-Path $env:USERPROFILE 'Downloads' }
$DropDir = if ($SetupPath -and (Test-Path $SetupPath) -and ((Split-Path -Parent $SetupPath) -notlike "$env:TEMP*")) { Split-Path -Parent $SetupPath } else { $Downloads }
$ApoUrl = 'https://sourceforge.net/projects/equalizerapo/files/1.4.2/EqualizerAPO-x64-1.4.2.exe/download'
$Work = Join-Path $env:TEMP ('UnmusiqueSetup-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null

# unpack the app that's embedded at the bottom of this file
$zipPath = Join-Path $Work 'app.zip'
[IO.File]::WriteAllBytes($zipPath, [Convert]::FromBase64String($Payload))
$AppSrc = Join-Path $Work 'app'
[IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $AppSrc)

function Get-ApoInfo {
    foreach ($key in 'HKLM:\SOFTWARE\EqualizerAPO', 'HKLM:\SOFTWARE\WOW6432Node\EqualizerAPO') {
        try {
            $p = Get-ItemProperty -Path $key -ErrorAction Stop
            $cfg = if ($p.ConfigPath) { $p.ConfigPath } elseif ($p.InstallPath) { Join-Path $p.InstallPath 'config' } else { $null }
            if ($cfg -and (Test-Path $cfg)) { return @{ Config = $cfg; Install = $p.InstallPath } }
        } catch {}
    }
    $d = Join-Path $env:ProgramFiles 'EqualizerAPO'
    if (Test-Path (Join-Path $d 'config')) { return @{ Config = (Join-Path $d 'config'); Install = $d } }
    return $null
}

# ------------------------------------------------------------------ elevated part (one UAC prompt)
$Elevated = @'
param([string]$Installer, [string]$Log)
function Get-ApoInfo {
    foreach ($key in 'HKLM:\SOFTWARE\EqualizerAPO', 'HKLM:\SOFTWARE\WOW6432Node\EqualizerAPO') {
        try {
            $p = Get-ItemProperty -Path $key -ErrorAction Stop
            $cfg = if ($p.ConfigPath) { $p.ConfigPath } elseif ($p.InstallPath) { Join-Path $p.InstallPath 'config' } else { $null }
            if ($cfg -and (Test-Path $cfg)) { return @{ Config = $cfg; Install = $p.InstallPath } }
        } catch {}
    }
    $d = Join-Path $env:ProgramFiles 'EqualizerAPO'
    if (Test-Path (Join-Path $d 'config')) { return @{ Config = (Join-Path $d 'config'); Install = $d } }
    return $null
}
function Has-Device {
    foreach ($k in 'HKLM:\SOFTWARE\EqualizerAPO\Child APOs', 'HKLM:\SOFTWARE\WOW6432Node\EqualizerAPO\Child APOs') {
        try { if (@(Get-ChildItem -Path $k -ErrorAction Stop).Count -gt 0) { return $true } } catch {}
    }
    return $false
}
try {
    if ($Installer) {
        Set-Content -Path $Log -Value 'installing'
        Start-Process -FilePath $Installer -ArgumentList '/S' -Wait
    }
    $apo = Get-ApoInfo
    if (-not $apo) { throw 'Equalizer APO did not finish installing.' }

    # let the user tick their headphones/speakers, unless that's already done
    $conf = Get-Process -Name 'Configurator' -ErrorAction SilentlyContinue
    if ($conf) { $conf | Wait-Process }
    elseif (-not (Has-Device)) {
        $exe = if ($apo.Install) { Join-Path $apo.Install 'Configurator.exe' } else { Join-Path (Split-Path $apo.Config) 'Configurator.exe' }
        if (Test-Path $exe) { Set-Content -Path $Log -Value 'devices'; Start-Process -FilePath $exe -Wait }
    }

    # connect Unmusique: our own include file, writable by normal users so the app never needs admin
    $boost = Join-Path $apo.Config 'unmusique.txt'
    if (-not (Test-Path $boost)) { [IO.File]::WriteAllText($boost, "# Unmusique`r`n", [Text.Encoding]::ASCII) }
    $cfg = Join-Path $apo.Config 'config.txt'
    $txt = if (Test-Path $cfg) { [IO.File]::ReadAllText($cfg) } else { '' }
    $txt = [regex]::Replace($txt, '(?im)^\s*Include:\s*(xarp-boost|thornveil)\.txt\s*\r?\n?', '')
    if ($txt -notmatch '(?im)^\s*Include:\s*unmusique\.txt\s*$') { $txt = $txt.TrimEnd() + "`r`nInclude: unmusique.txt`r`n" }
    [IO.File]::WriteAllText($cfg, $txt, [Text.Encoding]::ASCII)
    & icacls.exe $boost /grant '*S-1-5-32-545:(M)' | Out-Null
    Set-Content -Path $Log -Value 'ok'
} catch {
    Set-Content -Path $Log -Value ('error: ' + $_.Exception.Message)
}
'@

# ------------------------------------------------------------------ UI
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Unmusique Setup" Width="560" Height="560" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="NoResize" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI Variable Display, Segoe UI" UseLayoutRounding="True">
  <Window.Resources>
    <LinearGradientBrush x:Key="Chrome" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#FFFFFF" Offset="0"/>
      <GradientStop Color="#D9D9E2" Offset="0.42"/>
      <GradientStop Color="#7C7C88" Offset="0.5"/>
      <GradientStop Color="#C9C9D3" Offset="0.72"/>
      <GradientStop Color="#FFFFFF" Offset="1"/>
    </LinearGradientBrush>
    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#0C0B10"/>
      <Setter Property="Background" Value="{StaticResource Chrome}"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" CornerRadius="16" Padding="36,11" Background="{TemplateBinding Background}"
                    BorderBrush="#FFFFFF" BorderThickness="1" RenderTransformOrigin="0.5,0.5">
              <Border.RenderTransform><ScaleTransform x:Name="sc"/></Border.RenderTransform>
              <ContentPresenter HorizontalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Opacity" Value="0.45"/>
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
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Ghost" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#E4E4EC"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" CornerRadius="16" Padding="28,11" Background="#1EFFFFFF" BorderBrush="#40FFFFFF" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#34FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="X" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#A9A6B4"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Width="32" Height="28" CornerRadius="9" Background="Transparent">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#26FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Root" CornerRadius="26" Margin="16" BorderThickness="1" BorderBrush="#3DFFFFFF" Opacity="0" RenderTransformOrigin="0.5,0.5">
    <Border.RenderTransform><ScaleTransform x:Name="RootScale" ScaleX="0.95" ScaleY="0.95"/></Border.RenderTransform>
    <Border.Effect><DropShadowEffect BlurRadius="24" ShadowDepth="6" Opacity="0.6" Color="#000000"/></Border.Effect>
    <Border.Background>
      <RadialGradientBrush Center="0.5,0.15" GradientOrigin="0.5,0.1" RadiusX="0.9" RadiusY="0.95">
        <GradientStop Color="#2B2A33" Offset="0"/>
        <GradientStop Color="#121116" Offset="0.55"/>
        <GradientStop Color="#08080A" Offset="1"/>
      </RadialGradientBrush>
    </Border.Background>

    <Grid Margin="30,14,30,26">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid Grid.Row="0" x:Name="Drag" Background="Transparent" Height="30">
        <Button x:Name="CloseBtn" Style="{StaticResource X}" HorizontalAlignment="Right" Content="&#x2715;" FontSize="11"/>
      </Grid>

      <StackPanel Grid.Row="1" HorizontalAlignment="Center">
        <Image x:Name="Logo" Width="92" Height="92" RenderOptions.BitmapScalingMode="HighQuality" RenderTransformOrigin="0.5,0.5">
          <Image.RenderTransform><ScaleTransform x:Name="LogoScale"/></Image.RenderTransform>
          <Image.Effect><DropShadowEffect x:Name="LogoGlow" BlurRadius="28" ShadowDepth="0" Color="#FFFFFF" Opacity="0.25"/></Image.Effect>
        </Image>
        <TextBlock Text="Unmusique" FontFamily="Old English Text MT, Segoe UI Black" FontSize="38" Foreground="{StaticResource Chrome}"
                   HorizontalAlignment="Center" Margin="0,10,0,0">
          <TextBlock.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="0" Color="#FFFFFF" Opacity="0.3"/></TextBlock.Effect>
        </TextBlock>
        <TextBlock Text="Music widget, lyrics + EQ  &#xB7;  zero added delay" Foreground="#9A97A6" FontSize="13" HorizontalAlignment="Center" Margin="0,2,0,0"/>
      </StackPanel>

      <StackPanel Grid.Row="2" x:Name="Steps" VerticalAlignment="Center" Margin="10,22,10,8"/>

      <Grid Grid.Row="3" Height="4" Margin="10,0,10,18">
        <Border CornerRadius="2" Background="#1FFFFFFF"/>
        <Border x:Name="Bar" CornerRadius="2" HorizontalAlignment="Left" Width="0" Background="{StaticResource Chrome}">
          <Border.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="0" Color="#FFFFFF" Opacity="0.6"/></Border.Effect>
        </Border>
      </Grid>

      <StackPanel Grid.Row="4">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
          <Button x:Name="MainBtn" Style="{StaticResource Primary}" Content="Install"/>
          <Button x:Name="LaterBtn" Style="{StaticResource Ghost}" Content="Later" Margin="10,0,0,0" Visibility="Collapsed"/>
        </StackPanel>
        <TextBlock x:Name="Note" Text="Installs for your Windows account. Windows will ask for permission once."
                   Foreground="#77747F" FontSize="11.5" HorizontalAlignment="Center" TextAlignment="Center" TextWrapping="Wrap" Margin="0,10,0,0"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$UI = @{}
foreach ($n in 'Root','RootScale','Drag','CloseBtn','Logo','LogoScale','LogoGlow','Steps','Bar','MainBtn','LaterBtn','Note') { $UI[$n] = $window.FindName($n) }
$ErrorActionPreference = 'Continue'

$bc = New-Object Windows.Media.BrushConverter
function Brush($hex) { $bc.ConvertFromString($hex) }
function Anim($target, $prop, [double]$to, [int]$ms = 260) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation
    $a.To = $to
    $a.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($ms))
    $e = New-Object Windows.Media.Animation.CubicEase; $e.EasingMode = 'EaseOut'; $a.EasingFunction = $e
    $target.BeginAnimation($prop, $a)
}

$logoFile = Join-Path $AppSrc 'logo.png'
if (Test-Path $logoFile) {
    $b = New-Object Windows.Media.Imaging.BitmapImage
    $b.BeginInit(); $b.CacheOption = 'OnLoad'; $b.UriSource = New-Object Uri($logoFile); $b.EndInit()
    $UI.Logo.Source = $b
    $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri((Join-Path $AppSrc 'Unmusique.ico'))))
}

# ---------------- step rows
$Step = @{}
function Add-Step([string]$key, [string]$title, [string]$detail) {
    $row = New-Object Windows.Controls.Grid
    $row.Margin = New-Object Windows.Thickness(0, 7, 0, 7)
    $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(34)
    $c1 = New-Object Windows.Controls.ColumnDefinition
    $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1)

    $icon = New-Object Windows.Controls.Grid
    $icon.Width = 22; $icon.Height = 22; $icon.VerticalAlignment = 'Top'; $icon.Margin = New-Object Windows.Thickness(0, 1, 0, 0)
    $ring = New-Object Windows.Shapes.Ellipse
    $ring.Stroke = Brush '#44FFFFFF'; $ring.StrokeThickness = 2
    $spin = New-Object Windows.Shapes.Ellipse
    $spin.Stroke = Brush '#FFFFFF'; $spin.StrokeThickness = 2
    $dash = New-Object Windows.Media.DoubleCollection; $dash.Add(7); $dash.Add(30)
    $spin.StrokeDashArray = $dash; $spin.StrokeDashCap = 'Round'; $spin.Opacity = 0
    $spin.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
    $rot = New-Object Windows.Media.RotateTransform; $spin.RenderTransform = $rot
    $done = New-Object Windows.Controls.Border
    $done.CornerRadius = New-Object Windows.CornerRadius(11); $done.Background = $window.FindResource('Chrome'); $done.Opacity = 0
    $tick = New-Object Windows.Controls.TextBlock
    $tick.Text = [string][char]0x2713; $tick.Foreground = Brush '#0C0B10'; $tick.FontSize = 13; $tick.FontWeight = [Windows.FontWeights]::Bold
    $tick.HorizontalAlignment = 'Center'; $tick.VerticalAlignment = 'Center'
    $done.Child = $tick
    [void]$icon.Children.Add($ring); [void]$icon.Children.Add($spin); [void]$icon.Children.Add($done)

    $txt = New-Object Windows.Controls.StackPanel
    [Windows.Controls.Grid]::SetColumn($txt, 1)
    $t1 = New-Object Windows.Controls.TextBlock
    $t1.Text = $title; $t1.Foreground = Brush '#8E8B99'; $t1.FontSize = 14.5; $t1.FontWeight = [Windows.FontWeights]::SemiBold
    $t2 = New-Object Windows.Controls.TextBlock
    $t2.Text = $detail; $t2.Foreground = Brush '#6E6B79'; $t2.FontSize = 12; $t2.TextWrapping = 'Wrap'; $t2.Margin = New-Object Windows.Thickness(0, 2, 0, 0)
    [void]$txt.Children.Add($t1); [void]$txt.Children.Add($t2)
    [void]$row.Children.Add($icon); [void]$row.Children.Add($txt)
    [void]$UI.Steps.Children.Add($row)
    $Step[$key] = @{ Spin = $spin; Rot = $rot; Done = $done; Ring = $ring; Title = $t1; Detail = $t2 }
}

function Step-Active([string]$key, [string]$detail = $null) {
    $s = $Step[$key]
    $s.Title.Foreground = Brush '#F2F2F6'
    if ($detail) { $s.Detail.Text = $detail }
    Anim $s.Spin ([Windows.UIElement]::OpacityProperty) 1 200
    $a = New-Object Windows.Media.Animation.DoubleAnimation(0.0, 360.0, (New-Object Windows.Duration([TimeSpan]::FromMilliseconds(900))))
    $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $s.Rot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $a)
}
function Step-Done([string]$key, [string]$detail = $null) {
    $s = $Step[$key]
    $s.Title.Foreground = Brush '#D9D7E2'
    if ($detail) { $s.Detail.Text = $detail }
    Anim $s.Spin ([Windows.UIElement]::OpacityProperty) 0 150
    Anim $s.Done ([Windows.UIElement]::OpacityProperty) 1 300
}
function Step-Fail([string]$key, [string]$detail) {
    $s = $Step[$key]
    $s.Title.Foreground = Brush '#E36A7E'; $s.Detail.Text = $detail; $s.Detail.Foreground = Brush '#C9A0AA'
    Anim $s.Spin ([Windows.UIElement]::OpacityProperty) 0 150
    $s.Ring.Stroke = Brush '#E36A7E'
}
function Set-Bar([double]$frac) { Anim $UI.Bar ([Windows.FrameworkElement]::WidthProperty) ([Math]::Max(0, ($UI.Bar.Parent.ActualWidth) * $frac)) 380 }

$apoNow = Get-ApoInfo
Add-Step 'app' 'Install Unmusique' ('Puts Unmusique in your ' + (Split-Path -Leaf $DropDir) + ' folder, Start menu and desktop')
Add-Step 'apo' 'Equalizer APO' $(if ($apoNow) { 'Already installed, nothing to download' } else { 'Downloads the free audio engine Unmusique runs on (12 MB)' })
Add-Step 'link' 'Connect your audio' 'Allow the permission prompt, then tick your headphones or speakers'

# ---------------- install steps
$F = @{ Phase = 'idle'; Sync = $null; PS = $null; Proc = $null; ApoExe = $null; Log = (Join-Path $Work 'elevated.log'); NeedRestart = $false }

function Install-App {
    if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
    Copy-Item -Path (Join-Path $AppSrc '*') -Destination $InstallDir -Recurse -Force
    $sh = New-Object -ComObject WScript.Shell
    foreach ($dir in [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('Desktop'), $DropDir) {
        $l = $sh.CreateShortcut((Join-Path $dir 'Unmusique.lnk'))
        $l.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
        $l.Arguments = '"' + (Join-Path $InstallDir 'Unmusique.vbs') + '"'
        $l.WorkingDirectory = $InstallDir
        $l.IconLocation = (Join-Path $InstallDir 'Unmusique.ico') + ',0'
        $l.Description = 'Unmusique - volume booster and EQ'
        $l.Save()
    }
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unmusique'
    New-Item -Path $k -Force | Out-Null
    $vals = @{ DisplayName = 'Unmusique'; DisplayVersion = '1.0'; Publisher = 'x4rp'
               DisplayIcon = (Join-Path $InstallDir 'Unmusique.ico'); InstallLocation = $InstallDir
               UninstallString = ('"' + (Join-Path $env:WINDIR 'System32\wscript.exe') + '" "' + (Join-Path $InstallDir 'Uninstall.vbs') + '"') }
    foreach ($v in $vals.Keys) { New-ItemProperty -Path $k -Name $v -Value $vals[$v] -PropertyType String -Force | Out-Null }
    New-ItemProperty -Path $k -Name 'AppShortcut' -Value (Join-Path $DropDir 'Unmusique.lnk') -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $k -Name 'NoModify' -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $k -Name 'NoRepair' -Value 1 -PropertyType DWord -Force | Out-Null
}

function Start-Download {
    $F.ApoExe = Join-Path $Work 'EqualizerAPO-x64-1.4.2.exe'
    $F.Sync = [hashtable]::Synchronized(@{ Total = 0L; Read = 0L; Done = $false; Error = $null })
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($url, $out, $sync)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $req = [Net.HttpWebRequest]::Create($url)
            $req.UserAgent = 'Wget/1.21.4'
            $req.AllowAutoRedirect = $true
            $req.MaximumAutomaticRedirections = 10
            $resp = $req.GetResponse()
            $sync.Total = $resp.ContentLength
            $in = $resp.GetResponseStream()
            $fs = [IO.File]::Create($out)
            $buf = New-Object byte[] 65536
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $fs.Write($buf, 0, $n); $sync.Read += $n }
            $fs.Close(); $in.Close(); $resp.Close()
        } catch { $sync.Error = $_.Exception.Message }
        $sync.Done = $true
    }).AddArgument($ApoUrl).AddArgument($F.ApoExe).AddArgument($F.Sync)
    [void]$ps.BeginInvoke()
    $F.PS = $ps
}

function Test-Installer([string]$path) {
    if (-not (Test-Path $path)) { return $false }
    $len = (Get-Item $path).Length
    if ($len -lt 5MB) { return $false }
    $fs = [IO.File]::OpenRead($path); $b = New-Object byte[] 2; [void]$fs.Read($b, 0, 2); $fs.Close()
    return ($b[0] -eq 0x4D -and $b[1] -eq 0x5A)   # "MZ" = a real Windows program, not an error page
}

function Start-Elevated {
    $script = Join-Path $Work 'elevated.ps1'
    [IO.File]::WriteAllText($script, $Elevated, [Text.Encoding]::UTF8)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$script`"", '-Log', "`"$($F.Log)`"")
    if ($F.ApoExe) { $argList += @('-Installer', "`"$($F.ApoExe)`"") }
    if (Test-Path $F.Log) { Remove-Item -Path $F.Log -Force -ErrorAction SilentlyContinue }
    try {
        $F.Proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru
        return $true
    } catch { return $false }
}

function Remove-Setup {
    if ($SetupPath -and (Test-Path $SetupPath)) {
        # the .cmd has already exited and isn't locked, but retry briefly just in case
        Start-Process -FilePath (Join-Path $env:WINDIR 'System32\cmd.exe') -WindowStyle Hidden `
            -ArgumentList ('/c timeout /t 2 /nobreak >nul & del /f /q "' + $SetupPath + '"')
    }
}

function Finish {
    $F.Phase = 'done'
    Remove-Setup
    $where = Split-Path -Leaf $DropDir
    Set-Bar 1.0
    Anim $UI.LogoGlow ([Windows.Media.Effects.DropShadowEffect]::OpacityProperty) 0.6 600
    $UI.MainBtn.IsEnabled = $true
    if ($F.NeedRestart) {
        $UI.MainBtn.Content = 'Restart now'
        $UI.LaterBtn.Visibility = 'Visible'
        $UI.Note.Text = "Equalizer APO starts working after a restart. Unmusique is waiting in your $where folder."

    } else {
        $UI.MainBtn.Content = 'Open Unmusique'
        $UI.Note.Text = "All set. Unmusique is in your $where folder, Start menu and desktop. The setup file has been removed."

    }
}

function Fail([string]$key, [string]$msg, [string]$note) {
    Step-Fail $key $msg
    $F.Phase = 'failed'
    $UI.MainBtn.IsEnabled = $true; $UI.MainBtn.Content = 'Try again'
    $UI.Note.Text = $note
}

$tick = New-Object Windows.Threading.DispatcherTimer
$tick.Interval = [TimeSpan]::FromMilliseconds(120)
$tick.Add_Tick({
    switch ($F.Phase) {
        'download' {
            $sy = $F.Sync
            if ($sy.Total -gt 0) {
                $pct = [Math]::Min(1.0, $sy.Read / [double]$sy.Total)
                $Step['apo'].Detail.Text = ('Downloading from SourceForge...  {0}%' -f [int]($pct * 100))
                Set-Bar (0.2 + 0.4 * $pct)
            }
            if ($sy.Done) {
                if ($sy.Error -or -not (Test-Installer $F.ApoExe)) {
                    $tick.Stop()
                    Fail 'apo' "Couldn't download Equalizer APO." 'Check your internet connection, then press Try again.'
                    return
                }
                Step-Done 'apo' 'Downloaded Equalizer APO 1.4.2'
                $F.NeedRestart = $true
                $F.Phase = 'elevate-start'
            }
        }
        'elevate-start' {
            Step-Active 'link' 'Allow the Windows permission prompt...'
            Set-Bar 0.65
            if (Start-Elevated) { $F.Phase = 'elevated' }
            else {
                $tick.Stop()
                Fail 'link' 'Permission was not given.' 'Unmusique needs permission once to connect to your audio. Press Try again.'
            }
        }
        'elevated' {
            $state = if (Test-Path $F.Log) { "$(Get-Content -Path $F.Log -Raw -ErrorAction SilentlyContinue)".Trim() } else { '' }
            if ($state -eq 'devices') { $F.NeedRestart = $true }
            if ($state -eq 'installing') { $Step['link'].Detail.Text = 'Installing Equalizer APO quietly...'; Set-Bar 0.75 }
            elseif ($state -eq 'devices') { $Step['link'].Detail.Text = 'Tick your headphones or speakers in the window that opened, then press OK'; Set-Bar 0.85 }
            if ($F.Proc.HasExited) {
                $tick.Stop()
                Start-Sleep -Milliseconds 150
                $state = if (Test-Path $F.Log) { "$(Get-Content -Path $F.Log -Raw -ErrorAction SilentlyContinue)".Trim() } else { 'error: Setup was closed before it finished' }
                if ($state -eq 'ok') { Step-Done 'link' 'Unmusique is connected to your audio'; Finish }
                else { Fail 'link' ($state -replace '^error:\s*', '') 'Press Try again. If it keeps failing, send a screenshot to Claude.' }
            }
        }
    }
})

function Run-Install {
    $UI.MainBtn.IsEnabled = $false; $UI.MainBtn.Content = 'Installing...'
    $UI.Note.Text = 'Hang tight, this takes about a minute.'
    foreach ($k in 'app', 'apo', 'link') {
        $Step[$k].Ring.Stroke = Brush '#44FFFFFF'; $Step[$k].Detail.Foreground = Brush '#6E6B79'
    }
    Step-Active 'app'; Set-Bar 0.08
    $UI.Root.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{
        try { Install-App } catch {
            Fail 'app' ("Couldn't install: " + $_.Exception.Message) 'Press Try again.'
            return
        }
        Step-Done 'app' ('Unmusique is in your ' + (Split-Path -Leaf $DropDir) + ' folder, Start menu and desktop')
        Set-Bar 0.2
        if (Get-ApoInfo) {
            Step-Done 'apo' 'Already installed, nothing to download'
            $F.ApoExe = $null
            $F.Phase = 'elevate-start'
        } else {
            Step-Active 'apo' 'Connecting to SourceForge...'
            Start-Download
            $F.Phase = 'download'
        }
        $tick.Start()
    }) | Out-Null
}

$UI.MainBtn.Add_Click({
    switch ($F.Phase) {
        'idle'   { Run-Install }
        'failed' { Run-Install }
        'done' {
            if ($F.NeedRestart) { Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r /t 5 /c "Restarting to finish installing Unmusique"' -WindowStyle Hidden }
            else { Start-Process -FilePath (Join-Path $env:WINDIR 'System32\wscript.exe') -ArgumentList ('"' + (Join-Path $InstallDir 'Unmusique.vbs') + '"') }
            $window.Close()
        }
    } })
$UI.LaterBtn.Add_Click({ $window.Close() })
$UI.CloseBtn.Add_Click({ $window.Close() })
$UI.Drag.Add_MouseLeftButtonDown({ try { $window.DragMove() } catch {} })
$window.Add_Closed({
    try { Remove-Item -Path $Work -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    if ($PSCommandPath -and ($PSCommandPath -like "$env:TEMP*")) { Remove-Item -Path $PSCommandPath -Force -ErrorAction SilentlyContinue }
})

$window.Add_ContentRendered({
    Anim $UI.Root ([Windows.UIElement]::OpacityProperty) 1 320
    Anim $UI.RootScale ([Windows.Media.ScaleTransform]::ScaleXProperty) 1 450
    Anim $UI.RootScale ([Windows.Media.ScaleTransform]::ScaleYProperty) 1 450
    $breathe = New-Object Windows.Media.Animation.DoubleAnimation(0.15, 0.4, (New-Object Windows.Duration([TimeSpan]::FromMilliseconds(1800))))
    $breathe.AutoReverse = $true; $breathe.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $UI.LogoGlow.BeginAnimation([Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $breathe)
})

[void]$window.ShowDialog()
