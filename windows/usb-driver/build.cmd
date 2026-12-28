@echo off
rem Builds jetlink-usb-driver.exe and its tests into windows\usb-driver\build with
rem Visual Studio's C compiler. It runs as administrator from a folder that the
rem user can write to: static runtime, and DLLs come from System32 only (0x800).
setlocal
cd /d "%~dp0"
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set VS=%%i
if not defined VS echo No Visual Studio with the C++ tools was found.& exit /b 1
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
if not exist build mkdir build
rem mutants.py sets WARN: a broken line may also be an odd one
if not defined WARN set WARN=/W4 /WX
set FLAGS=/nologo /std:c11 /O2 /MT %WARN% /Fobuild\ /I..\..\JetlinkKit\Sources\CWinusb\include
set LIBS=newdev.lib setupapi.lib cfgmgr32.lib winusb.lib rpcrt4.lib advapi32.lib
set LIBRARY=..\..\JetlinkKit\Sources\CWinusb\jl_winusb.c
cl %FLAGS% main.c %LIBRARY% /Fe:build\jetlink-usb-driver.exe /link %LIBS% /SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup /DEPENDENTLOADFLAG:0x800 /MANIFEST:EMBED || exit /b 1
cl %FLAGS% tests.c /Fe:build\tests.exe /link %LIBS% || exit /b 1
cl %FLAGS% real.c %LIBRARY% /Fe:build\real.exe /link %LIBS% || exit /b 1
