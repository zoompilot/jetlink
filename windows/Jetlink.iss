; The installer, for one user and without administrator rights:
;   ISCC.exe /DVersion=0.11.2 windows\Jetlink.iss
; packs build\windows\app, as .github/workflows/windows.yml makes it, with LiteRT
; for AMD and Intel graphics cards. NVIDIA's TensorRT, 2 GB, comes straight from
; NVIDIA while it installs, on a PC with an NVIDIA card.
#define TensorRT "11.3.0.99"

[Setup]
AppId=Jetlink
AppName=Jetlink
AppVersion={#Version}
AppPublisherURL=https://github.com/zoompilot/jetlink
DefaultDirName={localappdata}\Programs\Jetlink
PrivilegesRequired=lowest
; Windows 11, and x64 alone: NVIDIA has no TensorRT for Windows on Arm.
MinVersion=10.0.22000
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
OutputDir=..\dist
OutputBaseFilename=Jetlink-{#Version}-Windows
SetupIconFile=Jetlink\Jetlink.ico
UninstallDisplayIcon={app}\Jetlink.exe
WizardStyle=modern dynamic
DisableProgramGroupPage=yes
SolidCompression=yes
ArchiveExtraction=full
; Closing its window leaves Jetlink in the notification area.
CloseApplications=force
RestartApplications=no

[Messages]
; Inno's own does not say that the processor is the reason.
WindowsVersionNotSupported=Jetlink needs a PC with an Intel or AMD processor. This one has an Arm processor.

[InstallDelete]
Type: filesandordirs; Name: "{app}\server\bin"
Type: filesandordirs; Name: "{app}\server\lib"; Check: NeedsTensorRT

[Files]
Source: "..\build\windows\app\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion
Source: "https://pypi.nvidia.com/tensorrt-cu13-libs/tensorrt_cu13_libs-{#TensorRT}-py3-none-win_amd64.whl"; DestName: "tensorrt.zip"; DestDir: "{app}\server\lib"; Hash: "9d504bd9f77a93b30f5c782c1a3cb3f4e53595ea100347360134e5adea198eff"; ExternalSize: 2_392_675_193; Flags: external download extractarchive recursesubdirs createallsubdirs ignoreversion; Check: NeedsTensorRT

[Icons]
Name: "{autoprograms}\Jetlink"; Filename: "{app}\Jetlink.exe"

[Registry]
; The app's "Open Jetlink when you sign in".
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "Jetlink"; Flags: dontcreatekey uninsdeletevalue

[Run]
Filename: "{app}\Jetlink.exe"; Description: "{cm:LaunchProgram,Jetlink}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/f /im Jetlink.exe /im jetlink-server.exe"; Flags: runhidden; RunOnceId: "Quit"

[UninstallDelete]
Type: filesandordirs; Name: "{app}\server\lib"

[Code]
// Not without NVIDIA's driver, and not again: the archive starts with its
// version and ends with sm89's library.
function NeedsTensorRT: Boolean;
var
  Lib: String;
begin
  Lib := ExpandConstant('{app}\server\lib\');
  Result := FileExists(ExpandConstant('{sys}\nvcuda.dll')) and not (
    DirExists(Lib + 'tensorrt_cu13_libs-{#TensorRT}.dist-info') and FileExists(Lib + 'tensorrt_libs\nvinfer_builder_resource_sm89_11.dll'));
end;
