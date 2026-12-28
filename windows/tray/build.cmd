@echo off
rem Builds with the C# compiler that is part of Windows 11.
rem out\JetlinkTray.exe is the app; out\try-with-fake-server runs without a real server.
setlocal
cd /d "%~dp0"
set CSC="%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /warnaserror+ /warn:4 /optimize+ /r:System.Web.Extensions.dll /r:System.Security.dll
if not exist out\try-with-fake-server mkdir out\try-with-fake-server
if not exist out-tests mkdir out-tests
%CSC% /target:winexe /out:out\JetlinkTray.exe JetlinkTray.cs || exit /b 1
%CSC% /target:exe /out:out\try-with-fake-server\jetlink-server.exe FakeServer.cs || exit /b 1
copy /y out\JetlinkTray.exe out\try-with-fake-server\ || exit /b 1
copy /y try.cmd out\try-with-fake-server\ || exit /b 1
%CSC% /target:exe /main:Tests /out:out-tests\Tests.exe Tests.cs JetlinkTray.cs || exit /b 1
