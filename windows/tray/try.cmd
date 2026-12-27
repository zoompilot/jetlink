@echo off
rem Runs the tray app with the fake server. Its log and password stay in this
rem folder, apart from those of a real Jetlink.
set LOCALAPPDATA=%~dp0data
rem This folder stands for NVIDIA's files, so none are downloaded.
if not exist "%~dp0..\lib\tensorrt" mkdir "%~dp0..\lib\tensorrt" || exit /b 1
start "" "%~dp0JetlinkTray.exe"
