# Installs, updates and uninstalls Jetlink-Setup.exe on a GitHub machine, and
# looks at what is left. It changes and deletes this user's Jetlink: never run
# it on a PC where Jetlink is in use.
param(
  [Parameter(Mandatory)] [string] $Setup,   # Jetlink-Setup.exe
  [Parameter(Mandatory)] [string] $Folder,  # the folder it was built from
  [Parameter(Mandatory)] [string] $Pictures # where the screenshots go
)
$ErrorActionPreference = 'Stop'
if (-not $env:GITHUB_ACTIONS) { throw 'This test deletes Jetlink of this user. It runs only on GitHub.' }

$app = "$env:LOCALAPPDATA\Programs\Jetlink"
$data = "$env:LOCALAPPDATA\Jetlink"
$link = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Jetlink.lnk"
$entry = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Jetlink_is1'
$run = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run'
$version = (Get-Content "$Folder\VERSION").Trim()
$logs = New-Item -ItemType Directory -Force "$Pictures\logs"
New-Item -ItemType Directory -Force "$data\models" | Out-Null
$failures = 0

function Check([string] $what, [bool] $ok) {
  if ($ok) { "ok      $what" } else { "FAILED  $what"; $script:failures++ }
}

# The exit code. Start-Process -Wait would wait for the tray app too.
function Launch([string] $program, [string[]] $arguments) {
  $script:calls++
  $p = Start-Process $program -PassThru -ArgumentList ($arguments + "/LOG=$logs\$calls.log")
  $null = $p.Handle # or ExitCode stays empty
  if (-not $p.WaitForExit(180000)) { $p.Kill($true); return 'did not end in 3 minutes' }
  $p.ExitCode
}
function Install { Launch $Setup (@('/VERYSILENT', '/SUPPRESSMSGBOXES') + $args) }
function Uninstall { Launch "$app\unins000.exe" @('/VERYSILENT', '/SUPPRESSMSGBOXES') }

function Tray { Get-Process JetlinkTray -ErrorAction Ignore | Where-Object Path -eq "$app\bin\JetlinkTray.exe" }
function Wait([scriptblock] $until) {
  for ($i = 0; $i -lt 60 -and -not (& $until); $i++) { Start-Sleep -Milliseconds 500 }
  [bool] (& $until)
}
function Files([string] $root) {
  Get-ChildItem $root -Recurse -File | Where-Object Name -notlike 'unins000.*' |
    ForEach-Object { $_.FullName.Substring($root.Length) + ' ' + (Get-FileHash $_.FullName).Hash } | Sort-Object
}
function SameFiles { -not (Compare-Object @(Files (Resolve-Path $Folder).Path) @(Files $app)) }
function DataKept { (Get-Content "$data\marker.txt") -eq 'mine' -and (Get-Content "$data\models\marker.onnx") -eq 'mine' }

Set-Content "$data\marker.txt" mine
Set-Content "$data\models\marker.onnx" mine

'--- a silent install'
Check 'it ends well' ((Install) -eq 0)
Check 'every file is there, and no other' (SameFiles)
Check 'it looked for the USB driver, and found no comma' ([bool] (Select-String -Quiet -SimpleMatch 'USB driver: answer 0x4A4C0001' "$logs\$calls.log"))
Check 'the server says its version' ((& "$app\bin\jetlink-server.exe" --version) -eq $version)
Check 'the Start menu opens the tray app' ((Test-Path $link) -and (New-Object -ComObject WScript.Shell).CreateShortcut($link).TargetPath -eq "$app\bin\JetlinkTray.exe")
Check 'Windows lists it with its version' ((Get-ItemProperty $entry).DisplayVersion -eq $version)
Check 'its support link is this project' ((Get-ItemProperty $entry).HelpLink -eq "https://github.com/$env:GITHUB_REPOSITORY")
Check 'it does not start Jetlink unless told' (-not (Tray))

'--- an update that starts Jetlink'
Set-Content "$app\bin\old.dll" old
Set-ItemProperty $entry DisplayVersion "0.1"
Check 'it ends well' ((Install '/START=1') -eq 0)
Check 'a file of the old version is gone' (SameFiles)
Check 'Windows lists it with the new version' ((Get-ItemProperty $entry).DisplayVersion -eq $version)
Check 'the tray app runs' (Wait { Tray })
Start-Sleep 5
$before = (Tray).Id
Check 'the tray app still runs' ([bool] $before)

'--- an update while Jetlink runs'
Check 'it ends well' ((Install '/START=1') -eq 0)
Check 'the files are there' (SameFiles)
Check 'the old tray app ended and a new one runs' (Wait { (Tray) -and (Tray).Id -ne $before })
Check 'the data is unchanged' (DataKept)

'--- a Jetlink that does not quit'
Get-Process JetlinkTray, jetlink-server -ErrorAction Ignore | Stop-Process -Force
$null = Wait { -not (Get-Process JetlinkTray, jetlink-server -ErrorAction Ignore) }
$mutex = [Threading.Mutex]::new($true, 'Local\JetlinkTray')
Set-Content "$app\bin\old.dll" old
Check 'the setup gives up' ((Install) -in 7, 8)
Get-Process JetlinkTray -ErrorAction Ignore | Stop-Process -Force
Check 'the uninstall gives up' ((Uninstall) -notin 0, 'did not end in 3 minutes')
Get-Process JetlinkTray -ErrorAction Ignore | Stop-Process -Force
Check 'nothing changed' ((Get-Content "$app\bin\old.dll") -eq 'old' -and (Test-Path "$app\bin\jetlink-server.exe") -and (Test-Path $entry))
$mutex.ReleaseMutex(); $mutex.Dispose()

'--- a silent uninstall while Jetlink runs'
Check 'the setup works again' ((Install '/START=1') -eq 0)
Check 'the tray app runs' (Wait { Tray })
Start-Sleep 5
[Microsoft.Win32.Registry]::SetValue($run, 'JetlinkTray', "`"$app\bin\JetlinkTray.exe`"")
Check 'it ends well' ((Uninstall) -eq 0)
Check 'nothing is left in Programs' (Wait { -not (Test-Path $app) })
Check 'nothing is left in the Start menu' (-not (Test-Path $link))
Check 'nothing is left in the list of programs' (-not (Test-Path $entry))
Check 'it does not start with Windows any more' ($null -eq [Microsoft.Win32.Registry]::GetValue($run, 'JetlinkTray', $null))
Check 'the data is still there' (DataKept)
Get-Process JetlinkTray, jetlink-server -ErrorAction Ignore | Stop-Process -Force

'--- another folder that has a bin of its own'
$other = "$env:RUNNER_TEMP\other"
New-Item -ItemType Directory "$other\bin" | Out-Null
Set-Content "$other\bin\mine.txt" mine
Check 'the install ends well' ((Install "/DIR=$other") -eq 0)
Check 'the uninstall ends well' ((Launch "$other\unins000.exe" @('/VERYSILENT', '/SUPPRESSMSGBOXES')) -eq 0)
Check 'the file that is not ours is still there' (Test-Path "$other\bin\mine.txt")

'--- by hand, with the keyboard'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$shell = New-Object -ComObject WScript.Shell
# Takes a picture of the window with this title and sends it the keys.
function Answer([string] $title, [string] $keys, [string] $picture) {
  $found = Wait { $shell.AppActivate($title) }
  Start-Sleep 2
  $screen = [Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bitmap = [Drawing.Bitmap]::new($screen.Width, $screen.Height)
  $graphics = [Drawing.Graphics]::FromImage($bitmap)
  $graphics.CopyFromScreen($screen.Location, [Drawing.Point]::Empty, $screen.Size)
  $bitmap.Save("$Pictures\$picture.png")
  $graphics.Dispose(); $bitmap.Dispose()
  if ($found) { $null = $shell.AppActivate($title); $shell.SendKeys($keys) }
  Check "the window for $picture" $found
}
$p = Start-Process $Setup -PassThru
Answer 'Setup - Jetlink' '{ENTER}' '1-install'
Check 'one Install page is all' (Wait { Test-Path $entry })
Answer 'Setup - Jetlink' '{ENTER}' '2-finished'
Check 'the setup ends' ($p.WaitForExit(30000))
Check 'the tray app starts' (Wait { Tray })
Start-Sleep 5
$p = Start-Process "$app\unins000.exe" -PassThru
Answer 'Jetlink Uninstall' '%y' '3-uninstall'
Check 'Jetlink is gone' (Wait { -not (Test-Path "$app\bin") })
Answer 'Jetlink Uninstall' '%y' '4-downloads'
Answer 'Jetlink Uninstall' '{ENTER}' '5-uninstalled'
Check 'the uninstall ends' ($p.WaitForExit(30000))
Check 'yes deletes the models' (-not (Test-Path "$data\models"))
Check 'and nothing else' ((Get-Content "$data\marker.txt") -eq 'mine')

if ($failures) { throw "$failures checks failed" }
'all checks passed'
