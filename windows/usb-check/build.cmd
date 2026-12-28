@echo off
rem Builds jetlink-usb-check.exe and its tests into windows\usb-check\build with
rem Visual Studio's C compiler. Static runtime: the exe needs nothing installed.
setlocal
cd /d "%~dp0"
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set VS=%%i
if not defined VS echo No Visual Studio with the C++ tools was found.& exit /b 1
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
if not exist build mkdir build
rem mutants.py sets WARN: a broken line may also be an odd one
if not defined WARN set WARN=/W4 /WX
set FLAGS=/nologo /std:c11 /O2 /MT %WARN% /Fobuild\ /I..\..\JetlinkKit\Sources\CWinusb\include
set LIBS=winusb.lib setupapi.lib cfgmgr32.lib rpcrt4.lib advapi32.lib bcrypt.lib
cl %FLAGS% main.c ..\..\JetlinkKit\Sources\CWinusb\jl_winusb.c /Fe:build\jetlink-usb-check.exe /link %LIBS% || exit /b 1
cl %FLAGS% tests.c /Fe:build\tests.exe /link %LIBS% || exit /b 1
