# Pictures of the app in each state, and what Narrator finds in each, as CI
# uploads them (windows.yml): most of us have no Windows PC.
#   windows\screenshots.ps1 build\windows\app\Jetlink.exe pictures
param([string]$App, [string]$Out, [switch]$Installed, [switch]$Service)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing, UIAutomationClient, UIAutomationTypes
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Native {
  public struct Rect { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct Contrast { public int Size, Flags; public string Scheme; }
  [DllImport("dwmapi.dll")]
  public static extern int DwmGetWindowAttribute(IntPtr window, int attribute, out Rect value, int size);
  [DllImport("user32.dll")]
  public static extern bool MoveWindow(IntPtr window, int x, int y, int width, int height, bool repaint);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern bool SystemParametersInfoW(int action, int size, ref Contrast value, int flags);
  public static void HighContrast() {
    var on = new Contrast { Size = Marshal.SizeOf<Contrast>(), Flags = 1, Scheme = "High Contrast Black" };
    if (!SystemParametersInfoW(0x43, on.Size, ref on, 2)) throw new System.ComponentModel.Win32Exception();
  }
}
'@
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = Resolve-Path $Out
$demos = Join-Path $PSScriptRoot 'Demo'

# One run of the app and its picture. $Press is a button to press first.
function Save-Window([string]$Name, [string[]]$Arguments, [int]$Width = 1000, [string]$Press) {
  $process = Start-Process $App -ArgumentList $Arguments -PassThru
  for ($i = 0; $i -lt 60 -and $process.MainWindowHandle -eq 0; $i++) { Start-Sleep -Milliseconds 500; $process.Refresh() }
  $window = $process.MainWindowHandle
  if ($window -eq 0) { throw "${Name}: Jetlink shows no window (exit code $($process.ExitCode))" }
  [Native]::MoveWindow($window, 0, 0, $Width, 700, $true) | Out-Null
  Start-Sleep 3
  $all = [Windows.Automation.Condition]::TrueCondition
  $element = [Windows.Automation.AutomationElement]::FromHandle($window)
  if ($Press) {
    $button = $element.FindAll('Descendants', $all) | Where-Object { $_.Current.Name -eq $Press } | Select-Object -First 1
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep 1
  }
  $at = New-Object Native+Rect
  [Native]::DwmGetWindowAttribute($window, 9, [ref]$at, 16) | Out-Null  # DWMWA_EXTENDED_FRAME_BOUNDS
  $picture = New-Object Drawing.Bitmap ($at.Right - $at.Left), ($at.Bottom - $at.Top)
  [Drawing.Graphics]::FromImage($picture).CopyFromScreen($at.Left, $at.Top, 0, 0, $picture.Size)
  $picture.Save("$Out\$Name.png")
  $element.FindAll('Descendants', $all) | ForEach-Object { "$($_.Current.LocalizedControlType): $($_.Current.Name)" } | Set-Content "$Out\$Name.txt"
  Stop-Process $process
  "saved $Name"
}

# The app with its own server, which has no GPU on a runner and says so, then
# with Windows' own renderer for LiteRT.
if ($Installed) {
  Save-Window 'installed-status' '--page', 'Status'
  Save-Window 'installed-logs' '--page', 'Logs'
  $env:JETLINK_LITERT_SOFTWARE_GPU = 1
  Save-Window 'installed-litert' '--page', 'Status'
  $env:JETLINK_LITERT_SOFTWARE_GPU = $null
  return
}
# The app beside its service, which test-service.ps1 has serving.
if ($Service) {
  foreach ($page in 'Status', 'Settings', 'Logs') { Save-Window "service-$($page.ToLower())" '--page', $page }
  return
}
foreach ($theme in 'light', 'dark') {
  foreach ($demo in Get-ChildItem $demos) { Save-Window "status-$($demo.BaseName)-$theme" '--demo', $demo.FullName, '--theme', $theme }
  $driving = '--demo', "$demos\driving.json", '--theme', $theme
  foreach ($page in 'Models', 'Settings') { Save-Window "$($page.ToLower())-$theme" ($driving + '--page', $page) }
  foreach ($demo in 'waiting', 'driving', 'benchmarking', 'benchmarked') {
    Save-Window "benchmark-$demo-$theme" '--demo', "$demos\$demo.json", '--theme', $theme, '--page', 'Benchmark'
  }
  Save-Window "models-ask-$theme" ($driving + '--page', 'Models') -Press 'Use model, Springbock Model'
  Save-Window "models-menu-$theme" ($driving + '--page', 'Models') -Press 'More options for Fairy Tale Model v1.1'
}
Save-Window 'narrow-status' $driving -Width 480
Save-Window 'narrow-models' ($driving + '--page', 'Models') -Width 480
Save-Window 'narrow-benchmark' '--demo', "$demos\benchmarked.json", '--page', 'Benchmark' -Width 480
[Native]::HighContrast()
$driving = '--demo', "$demos\driving.json"
Save-Window 'contrast-status' $driving
Save-Window 'contrast-models' ($driving + '--page', 'Models')
Save-Window 'contrast-benchmark' '--demo', "$demos\benchmarked.json", '--page', 'Benchmark'
