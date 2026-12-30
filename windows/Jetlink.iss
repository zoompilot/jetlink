; The installer: for one user and without administrator rights, or for all users,
; which also sets up the service that serves the comma before anyone signs in:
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
; %LOCALAPPDATA%\Programs for one user, Program Files for all: only an
; administrator may change what a service runs.
DefaultDirName={autopf}\Jetlink
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog commandline
UsedUserAreasWarning=no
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
PrivilegesRequiredOverrideTitle=When should Jetlink start?
PrivilegesRequiredOverrideInstruction=Choose when Jetlink starts
PrivilegesRequiredOverrideText2=%1 can start when you sign in and open it, or with the PC, before anyone signs in. Starting with the PC is for all users and needs an administrator.
PrivilegesRequiredOverrideAllUsers=Start with the &PC, for all users
PrivilegesRequiredOverrideCurrentUserRecommended=Start when I &open it, for me only (recommended)
; Shown for an older Windows and for an Arm processor. Inno's own names neither.
WindowsVersionNotSupported=Jetlink needs Windows 11 on an Intel or AMD processor.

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
Filename: "{sys}\net.exe"; Parameters: "stop Jetlink"; Flags: runhidden logoutput; RunOnceId: "StopService"; Check: IsAdminInstallMode
Filename: "{sys}\sc.exe"; Parameters: "delete Jetlink"; Flags: runhidden logoutput; RunOnceId: "DeleteService"; Check: IsAdminInstallMode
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

const
  ServiceKey = 'SYSTEM\CurrentControlSet\Services\Jetlink';
  UninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Jetlink_is1';

function HasService: Boolean;
begin
  Result := RegKeyExists(HKLM, ServiceKey);
end;

// The exit code of one of Windows' own programs.
function Run(Name, Parameters: String): Integer;
begin
  if not ExecAndLogOutput(ExpandConstant('{sys}\') + Name, Parameters, '', SW_SHOWNORMAL, ewWaitUntilTerminated, Result, nil) then
    Result := -1;
  Log(Format('%s %s: %d', [Name, Parameters, Result]));
end;

procedure Must(Name, Parameters: String);
var
  Code: Integer;
begin
  Code := Run(Name, Parameters);
  if Code <> 0 then
    RaiseException(Format('Jetlink''s service could not be set up. %s %s ended with %d.', [Name, Parameters, Code]));
end;

// The two would run two servers, and one alone can have the comma.
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  if IsAdminInstallMode then begin
    if RegKeyExists(HKCU, UninstallKey) then
      Result := 'Jetlink is installed for you only. Uninstall it in Settings > Apps > Installed apps, then run this again. Your models are kept.'
    else if HasService then
      Run('net.exe', 'stop Jetlink');
  end else if HasService then
    Result := 'Jetlink is installed for all users. To change that, uninstall it in Settings > Apps > Installed apps, then run this again.';
end;

procedure SetUpService;
var
  Data, Mine, Command: String;
  IsNew: Boolean;
begin
  Data := ExpandConstant('{commonappdata}\Jetlink');
  IsNew := not HasService;
  Command := Format('Jetlink binPath= "\"%s\" --service" start= auto obj= "NT SERVICE\Jetlink" DisplayName= "Jetlink"', [ExpandConstant('{app}\Jetlink.exe')]);
  if IsNew then
    Must('sc.exe', 'create ' + Command)
  else
    Must('sc.exe', 'config ' + Command);
  Must('sc.exe', 'description Jetlink "Runs the comma''s big model on this PC, with nobody signed in."');
  Must('sc.exe', 'failure Jetlink reset= 86400 actions= restart/5000/restart/5000/restart/60000');
  // The models of an install for one user, renamed when nothing is in the way
  // and copied otherwise. Up to 7 is robocopy's success.
  Mine := ExpandConstant('{localappdata}\jetlink');
  if IsNew and DirExists(Mine) then
    if DirExists(Data) or not RenameFile(Mine, Data) then
      if Run('robocopy.exe', '"' + Mine + '" "' + Data + '" /E /MOVE /XJ /XD logs /R:1 /W:1 /NP /NFL /NDL') > 7 then
        Log('Some models stayed in ' + Mine);
  // The service alone changes its data, and users read it. Any user may create
  // a folder in ProgramData, so one that is there already is taken over.
  ForceDirectories(Data);
  if IsNew then begin
    Must('icacls.exe', '"' + Data + '" /setowner *S-1-5-32-544 /T /C /Q');
    Must('icacls.exe', '"' + Data + '" /reset /T /C /Q');
  end;
  Must('icacls.exe', '"' + Data + '" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-5-32-545:(OI)(CI)RX "NT SERVICE\Jetlink:(OI)(CI)M" /Q');
  if Run('net.exe', 'start Jetlink') <> 0 then
    SuppressibleMsgBox('Jetlink''s service did not start. Restart the PC. If that does not help, see the log in ' + Data + '\logs.', mbError, MB_OK, IDOK);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssPostInstall) and IsAdminInstallMode then
    SetUpService;
end;
