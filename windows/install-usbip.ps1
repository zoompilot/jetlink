# The USB port that test_usb.py plugs its emulated comma into, for CI
# (windows.yml), which pins it in USBIP_EXE and USBIP_SHA256.
$ErrorActionPreference = 'Stop'
$setup = "$env:RUNNER_TEMP\usbip.exe"
curl.exe -fsSL --retry 3 -o $setup $env:USBIP_EXE
if ((Get-FileHash $setup).Hash -ne $env:USBIP_SHA256) { throw 'usbip.exe does not match its pinned sha256' }
Start-Process $setup '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-' -Wait
if (-not (Get-PnpDevice -Status OK | Where-Object FriendlyName -match 'USBip')) { throw 'usbip did not install its USB controller' }
pip install numpy
if ($LASTEXITCODE -ne 0) { throw "pip ended with $LASTEXITCODE" }
