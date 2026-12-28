; Jetlink-Setup.exe, with Inno Setup 6.7 or newer:
;   ISCC.exe windows\setup\Jetlink.iss
; packs dist\Jetlink, which .github/workflows/windows.yml makes.
; Silent: Jetlink-Setup.exe /VERYSILENT /SUPPRESSMSGBOXES [/START=1], where
; /START=1 starts Jetlink at the end. The exit code is 0 when all went well.

#define Source "..\..\dist\Jetlink"
#define Handle FileOpen(Source + "\VERSION")
#if !Handle
  #error dist\Jetlink\VERSION is missing. Build the folder first.
#endif
#define Version Trim(FileRead(Handle))
#expr FileClose(Handle)
; owner/name of the project that builds it
#define Repository GetEnv("GITHUB_REPOSITORY")
#if Repository == ""
  #define Repository "zoompilot/jetlink"
#endif

[Setup]
AppId=Jetlink
AppName=Jetlink
AppVersion={#Version}
AppSupportURL=https://github.com/{#Repository}
VersionInfoVersion={#Copy(Version, 1, Pos("-", Version + "-") - 1)}
OutputDir=..\..\dist\setup
OutputBaseFilename=Jetlink-Setup
DefaultDirName={localappdata}\Programs\Jetlink
UninstallDisplayIcon={app}\bin\JetlinkTray.exe
PrivilegesRequired=lowest
; Windows 11. x64os: NVIDIA's files are for x64 only, so not Windows on Arm
MinVersion=10.0.22000
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
SolidCompression=yes
WizardStyle=modern
; The only pages left are Ready to Install and Finished
DisableDirPage=yes
DisableProgramGroupPage=yes

[Messages]
ReadyLabel2b=Click Install to install Jetlink, or to update it.%n%nAt its first start Jetlink downloads the driving model and NVIDIA's files, more than 1 GB. Use a network without a data limit.

[InstallDelete]
; An update leaves no files of the old version. Only for our own folder: /DIR= can name any.
Type: filesandordirs; Name: "{app}\bin"; Check: IsUpdate

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs

[Icons]
Name: "{autoprograms}\Jetlink"; Filename: "{app}\bin\JetlinkTray.exe"

[Registry]
; "Start with Windows" in the tray app's menu sets it
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "JetlinkTray"; Flags: dontcreatekey uninsdeletevalue

[Run]
; The app looks for the comma's USB driver at its start, and offers to install it
Filename: "{app}\bin\JetlinkTray.exe"; Parameters: "{code:TrayArguments}"; Description: "Start Jetlink"; Flags: nowait postinstall; Check: StartAtEnd

[Code]
function IsUpdate: Boolean;
begin
  Result := FileExists(ExpandConstant('{app}\bin\JetlinkTray.exe')) and FileExists(ExpandConstant('{app}\unins000.exe'));
end;

function StartAtEnd: Boolean;
begin
  Result := not WizardSilent or (ExpandConstant('{param:START|0}') = '1');
end;

{ Nobody sits at a silent setup. }
function TrayArguments(Param: String): String;
begin
  if WizardSilent then Result := '--no-offer' else Result := '';
end;

{ The USB driver after each install and update. The setup itself has no
  administrator rights and needs none: whatever happens here, it is done.
  One place asks: the tray app, at its start or with --usb-driver alone. }
procedure CurStepChanged(Step: TSetupStep);
var
  Code: Integer;
begin
  if (Step = ssPostInstall) and WizardSilent then begin
    if Exec(ExpandConstant('{app}\bin\jetlink-usb-driver.exe'), '', '', SW_HIDE, ewWaitUntilTerminated, Code) then
      Log(Format('USB driver: answer 0x%.8x (0: installed, 4A4C0001: no comma, 4A4C0002: not installed)', [Code]))
    else
      Log('USB driver: the check did not start: ' + SysErrorMessage(Code));
  end;
  if (Step = ssDone) and not WizardSilent and not WizardForm.RunList.Checked[0] then
    if not Exec(ExpandConstant('{app}\bin\JetlinkTray.exe'), '--usb-driver', '', SW_SHOWNORMAL, ewNoWait, Code) then
      Log('--usb-driver did not start: ' + SysErrorMessage(Code));
end;

{ Windows does not open a program that runs for writing. }
function InUse(Name: String): Boolean;
begin
  Name := ExpandConstant('{app}\bin\') + Name;
  Result := False;
  if FileExists(Name) then
    try
      TFileStream.Create(Name, fmOpenReadWrite or fmShareExclusive).Free;
    except
      Result := True;
    end;
end;

{ The mutex is the tray app's, from any folder: it finds a copy that was not installed, too. }
function Running: Boolean;
begin
  Result := CheckForMutexes('Local\JetlinkTray') or InUse('JetlinkTray.exe') or InUse('jetlink-server.exe');
end;

{ False: Jetlink still runs, and the user gave up or cannot be asked. }
function StopJetlink(Silent: Boolean): Boolean;
var
  Tray: String;
  Code, I: Integer;
begin
  Tray := ExpandConstant('{app}\bin\JetlinkTray.exe');
  if Running and FileExists(Tray) then begin
    Log('Jetlink runs: asking it to quit');
    { Not waited for: a tray app that does not know --quit shows a message and stays. }
    if not Exec(Tray, '--quit', '', SW_SHOWNORMAL, ewNoWait, Code) then
      Log('--quit did not start: ' + SysErrorMessage(Code));
    for I := 1 to 120 do
      if Running then Sleep(250);
  end;
  Result := not Running;
  while not Result do begin
    Log('Jetlink still runs');
    if Silent then Exit;
    if MsgBox('Jetlink is still running.' #13#10#13#10 'Right-click its icon in the taskbar''s corner and choose Quit. Close its other windows. Then click Retry.',
      mbError, MB_RETRYCANCEL) <> IDRETRY then Exit;
    Result := not Running;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  if not StopJetlink(WizardSilent) then
    Result := 'Jetlink is still running. Nothing was changed. Quit Jetlink, then start this setup again.';
end;

procedure DeleteDownloads;
var
  Names: TArrayOfString;
  I: Integer;
  Found: Boolean;
begin
  { Only these: the settings, the log and the password stay. }
  Found := False;
  Names := ['models', 'engines', 'tensorrt'];
  for I := 0 to High(Names) do begin
    Names[I] := ExpandConstant('{localappdata}\Jetlink\') + Names[I];
    Found := Found or DirExists(Names[I]);
  end;
  if not Found then Exit;
  if MsgBox('Delete the downloaded models and NVIDIA files too? They use several GB.' #13#10#13#10 'Choose No if you want to install Jetlink again.',
    mbConfirmation, MB_YESNO or MB_DEFBUTTON2) <> IDYES then Exit;
  for I := 0 to High(Names) do
    if DirExists(Names[I]) and not DelTree(Names[I], True, True, True) then
      MsgBox('This folder could not be deleted completely:' #13#10 + Names[I], mbError, MB_OK);
end;

procedure CurUninstallStepChanged(Step: TUninstallStep);
begin
  if (Step = usAppMutexCheck) and not StopJetlink(UninstallSilent) then Abort;
  if (Step = usPostUninstall) and not UninstallSilent then DeleteDownloads;
end;
