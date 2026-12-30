# Installs Jetlink for all users, tries its service and removes it, as CI does
# (windows.yml). It needs an administrator, a PC without Jetlink, and usbip-win2
# for the comma (install-usbip.ps1).
#   windows\test-service.ps1 dist\Jetlink-0.12.0-Windows.exe pictures
param([string]$Setup, [string]$Pictures)
$ErrorActionPreference = 'Stop'
$app = "$env:ProgramFiles\Jetlink"
$data = "$env:ProgramData\Jetlink"
$log = "$data\logs\jetlink.log"
$key = 'HKLM:\SYSTEM\CurrentControlSet\Services\Jetlink'

function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

function Install {
  $run = Start-Process $Setup '/ALLUSERS', '/VERYSILENT', '/SUPPRESSMSGBOXES', "/LOG=$pwd\service.log" -Wait -PassThru
  Get-Content service.log | Select-String ' (sc|net|icacls|robocopy)\.exe ', 'exception', 'error'
  Assert ($run.ExitCode -eq 0) "the installer ended with $($run.ExitCode)"
}

# Waits until the service's window, over its pipe, passes $Test. $Say goes to it first.
function Wait-Window([scriptblock]$Test, [string]$What, [string]$Say) {
  $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', 'Jetlink', 'InOut', 'Asynchronous')
  try {
    $pipe.Connect(30000)
    if ($Say) {
      $words = [Text.Encoding]::UTF8.GetBytes("$Say`n")
      $pipe.Write($words, 0, $words.Length)
    }
    $reader = [IO.StreamReader]::new($pipe)
    $end = (Get-Date).AddSeconds(60)
    $last = 'nothing'
    while ((Get-Date) -lt $end) {
      $read = $reader.ReadLineAsync()
      if (-not $read.Wait(60000) -or $null -eq $read.Result) { break }
      $message = $read.Result | ConvertFrom-Json
      if (-not $message.window) { continue }
      $last = $read.Result
      if (& $Test $message) { "ok: $What"; return }
    }
    throw "$What`: the last window was $last"
  } finally { $pipe.Dispose() }
}

try {
  # A user's models come along.
  $mine = "$env:LOCALAPPDATA\jetlink"
  if (Test-Path $mine) { Remove-Item $mine -Recurse }
  New-Item -ItemType Directory "$mine\models" | Out-Null
  Set-Content "$mine\models\mine.txt" 'mine'

  Install
  $service = Get-CimInstance Win32_Service -Filter "Name='Jetlink'"
  Assert ($service.StartName -eq 'NT SERVICE\Jetlink') "the service runs as $($service.StartName)"
  Assert ($service.StartMode -eq 'Auto' -and $service.State -eq 'Running') "the service is $($service.StartMode), $($service.State)"
  Assert (Test-Path "$data\models\mine.txt") "the user's models did not move"
  icacls $data
  $me = (Get-Acl "$data\models\mine.txt").Access.IdentityReference.Value
  Assert ($me -contains 'NT SERVICE\Jetlink') 'the service has no access to the models that moved'

  # No card here, so it says why and tries again.
  Wait-Window { $args[0].window.summary.tone -eq 'bad' -and $args[0].running } 'a server that cannot serve says so'

  # With Windows' own renderer for LiteRT.
  New-ItemProperty $key Environment -PropertyType MultiString -Value 'JETLINK_LITERT_SOFTWARE_GPU=1' | Out-Null
  Restart-Service Jetlink
  Wait-Window { $null -ne $args[0].window.engine -and $args[0].window.runtime } 'the server serves'
  $server = Get-CimInstance Win32_Process -Filter "Name='jetlink-server.exe'"
  Assert (@($server).Count -eq 1) "$(@($server).Count) servers run"
  Assert ($server.SessionId -eq 0) "the server runs in session $($server.SessionId)"
  $owner = Invoke-CimMethod -InputObject $server -MethodName GetOwner
  Assert ($owner.User -eq 'Jetlink') "the server runs as $($owner.Domain)\$($owner.User)"

  # The service's account can have the comma.
  python -u "$PSScriptRoot\test_usb.py" service
  Assert ($LASTEXITCODE -eq 0) 'the service does not serve a comma'

  & "$PSScriptRoot\screenshots.ps1" "$app\Jetlink.exe" $Pictures -Service
  Assert ((Get-Service Jetlink).Status -eq 'Running') 'closing the app stopped the service'
  Assert (@(Get-Process jetlink-server).Count -eq 1) 'the app started a server of its own'

  Wait-Window { -not $args[0].running } 'the server stops' 'server-stop'
  Wait-Window { $args[0].running -and $null -ne $args[0].window.engine } 'the server starts' 'server-start'

  # A server that dies comes back, and so does a service.
  Stop-Process -Name jetlink-server -Force
  Start-Sleep 1
  Wait-Window { $null -ne $args[0].window.engine } 'the server comes back'
  Stop-Process -Name Jetlink -Force
  Start-Sleep 8
  Wait-Window { $null -ne $args[0].window.engine } 'the service comes back'

  # An update, over a running service.
  Install
  Wait-Window { $null -ne $args[0].window.engine } 'the service serves after an update'

  $uninstall = Start-Process "$app\unins000.exe" '/VERYSILENT', '/SUPPRESSMSGBOXES' -Wait -PassThru
  Assert ($uninstall.ExitCode -eq 0) "the uninstaller ended with $($uninstall.ExitCode)"
  Assert (-not (Test-Path $key)) 'the uninstaller left the service'
  Assert (-not (Get-Process jetlink-server, Jetlink -ErrorAction SilentlyContinue)) 'the uninstaller left Jetlink running'
  Assert (-not (Test-Path "$app\Jetlink.exe")) 'the uninstaller left the app'
  Assert (Test-Path "$data\models\mine.txt") 'the uninstaller took the models'
} catch {
  if (Test-Path $log) { Get-Content $log -Tail 80 }
  Get-WinEvent -FilterHashtable @{ LogName = 'System', 'Application'; Level = 1, 2, 3 } -MaxEvents 15 -ErrorAction SilentlyContinue |
    Format-List TimeCreated, ProviderName, Message
  throw
}
