; Connective Windows installer (Inno Setup 6).
; Built on Windows CI from the release tree; never hand-edited binaries.
;
;   iscc /DAppVersion=0.3.0-beta.1 /DSourceDir=C:\build\stage packaging\windows\connective.iss
;
; Layout (see docs/WINDOWS.md "Installed layout"):
;   {app}\versions\<ver>\...   immutable per-version trees
;   {app}\current.txt           active version pointer (atomically replaced)
;   {app}\updater\...           connective-updater.exe
; User data (%LOCALAPPDATA%\Connective) lives outside {app} and is
; never touched by install/upgrade; uninstall removes it only when the
; user ticks the task.
#define MyAppName "Connective"
#ifndef AppVersion
  #define AppVersion "0.0.0-dev"
#endif
#ifndef SourceDir
  #define SourceDir "stage"
#endif

[Setup]
AppId={{8E2C9F4A-3B1D-4E6A-9C2F-7A5B1D3E8F01}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppVerName={#MyAppName} {#AppVersion}
AppPublisher=Connective
AppPublisherURL=https://github.com/MahdiyarIsHere/Connective
AppSupportURL=https://github.com/MahdiyarIsHere/Connective/issues
; AF_UNIX sockets need Win10 1803+; wintun needs 1809+. Refuse older
; systems at install time instead of failing mysteriously at runtime.
MinVersion=10.0.17763
LicenseFile=..\THIRD_PARTY_NOTICES.md
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=commandline
; Without this, Inno builds a 32-bit installer and {autopf} resolves
; to C:\Program Files (x86) even on 64-bit Windows (observed on a
; real dual-boot install: shortcut pointed into Program Files (x86)).
; The app is x64-only (Flutter windows x64 runner + amd64 sing-box/
; wintun payloads), so force 64-bit AND refuse ARM64: x64compatible
; would happily install on ARM64 (x64 emulation) where the amd64
; wintun driver cannot load and TUN is dead.
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
OutputDir=installer-out
OutputBaseFilename=Connective-{#AppVersion}-windows-x64-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\versions\{#AppVersion}\connective.exe
; Upgrades reuse the same AppId: install-over works, shortcuts stay valid.
UsePreviousAppDir=yes
DirExistsWarning=no
; Restart Manager closes processes holding files being replaced (our
; image names only); the pre-install warning below sets expectations.
CloseApplications=yes
; connective-updater.exe included: a detached updater waiting for
; the app to close (up to 15 min) locks {app}\updater\*.exe, which
; [Files] overwrites — omitting it wedged install/uninstall on a
; file-in-use error instead of closing the waiter first.
CloseApplicationsFilter=connective.exe,connectived.exe,connective-helper.exe,sing-box.exe,connective-updater.exe

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
; NOTE: no "removedata" task — WizardIsTaskSelected is illegal during
; uninstall (runtime error 4:94). User-data removal is asked via a
; confirmation prompt in CurUninstallStepChanged below instead.

[Files]
; Versioned tree. Everything under versions\<ver> is immutable at runtime;
; the updater activates new versions by rewriting current.txt atomically.
Source: "{#SourceDir}\versions\{#AppVersion}\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SourceDir}\updater\*"; DestDir: "{app}\updater"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SourceDir}\current.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\versions\{#AppVersion}\connective.exe"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\versions\{#AppVersion}\connective.exe"; Tasks: desktopicon

[Run]
; runasoriginaluser: the installer runs elevated (admin), but the
; app must start as the original (unelevated) user — an elevated
; first run made %LOCALAPPDATA%/socket/config admin-owned and broke
; every later unelevated launch.
Filename: "{app}\versions\{#AppVersion}\connective.exe"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent shellexec runasoriginaluser

[UninstallDelete]
; Trees/pointers the in-app updater adds are not in Inno's install
; records: without these, uninstall orphaned every updater-installed
; version (and the current.txt pointing into them). Also covered:
; the current/previous symlink pair (best-effort on Windows), the
; updater's own tree under {app}\updater, and the atomic-pointer
; temp files (.current.tmp from symlink activation, .*.txt.tmp
; from pointer rewrites).
Type: filesandordirs; Name: "{app}\versions"
Type: filesandordirs; Name: "{app}\staging"
Type: filesandordirs; Name: "{app}\updater"
Type: filesandordirs; Name: "{app}\current"
Type: filesandordirs; Name: "{app}\previous"
Type: files; Name: "{app}\current.txt"
Type: files; Name: "{app}\previous.txt"
Type: files; Name: "{app}\.current.tmp"
Type: files; Name: "{app}\.current.txt.tmp"
Type: files; Name: "{app}\.previous.txt.tmp"

[Code]
const
  DataDirName = 'Connective';

{ Numeric segment Idx (1-based) of a dotted version core; 0 when
  the version has fewer segments. Top-level helper (no nested
  routines — Pascal Script support for them is not guaranteed). }
function VersionSegment(S: String; Idx: Integer): Integer;
var
  I, Count, StartPos: Integer;
  Seg: String;
begin
  Result := 0;
  Count := 1;
  StartPos := 1;
  Seg := '';
  for I := 1 to Length(S) do
  begin
    if S[I] = '.' then
    begin
      if Count = Idx then
        Seg := Copy(S, StartPos, I - StartPos);
      Count := Count + 1;
      StartPos := I + 1;
    end;
  end;
  if (Seg = '') and (Count = Idx) then
    Seg := Copy(S, StartPos, Length(S) - StartPos + 1);
  Result := StrToIntDef(Trim(Seg), 0);
end;

{ Compare dotted versions with an optional -suffix, segment-wise
  on the numeric core; a bare release outranks its suffixed builds
  (6.0.4 > 6.0.4-beta.1, and a suffixed core-equal never beats a
  plain newer core). Returns >0 when A > B, 0 when equal, <0 else. }
function CompareVersions(A, B: String): Integer;
var
  AI, BI, N, I, AV, BV: Integer;
  ACore, BCore, ASuf, BSuf: String;
begin
  A := Trim(A); B := Trim(B);
  if (Length(A) > 0) and (A[1] = 'v') then A := Copy(A, 2, Length(A));
  if (Length(B) > 0) and ((B[1] = 'v') or (B[1] = 'V')) then B := Copy(B, 2, Length(B));
  AI := Pos('-', A); BI := Pos('-', B);
  if AI > 0 then begin ACore := Copy(A, 1, AI - 1); ASuf := Copy(A, AI + 1, Length(A)); end
  else begin ACore := A; ASuf := ''; end;
  if BI > 0 then begin BCore := Copy(B, 1, BI - 1); BSuf := Copy(B, BI + 1, Length(B)); end
  else begin BCore := B; BSuf := ''; end;
  Result := 0;
  N := 4;
  I := 1;
  while I <= N do
  begin
    AV := VersionSegment(ACore, I);
    BV := VersionSegment(BCore, I);
    if AV <> BV then
    begin
      if AV > BV then Result := 1 else Result := -1;
      I := N + 1;
    end
    else
      I := I + 1;
  end;
  if Result = 0 then
  begin
    if (ASuf = '') and (BSuf <> '') then Result := 1
    else if (ASuf <> '') and (BSuf = '') then Result := -1
    else if ASuf > BSuf then Result := 1
    else if ASuf < BSuf then Result := -1;
  end;
end;

{ Read the first line of an installed current.txt pointer. }
function ReadInstalledVersion(Dir: String): String;
var
  Lines: TArrayOfString;
begin
  Result := '';
  if FileExists(Dir + '\current.txt') then
  begin
    if LoadStringsFromFile(Dir + '\current.txt', Lines) and
       (GetArrayLength(Lines) > 0) then
      Result := Trim(Lines[0]);
  end;
end;

{ Warn before replacing a live install: killing the core mid-tunnel
  drops the VPN. The user disconnects first, or accepts the drop.
  Silent installs never prompt (automation owns the decision).
  Downgrade guard (interactive AND silent): an installer older
  than the version current.txt already points at (e.g. after an
  in-app update) must refuse — [Files] would otherwise overwrite
  current.txt/shortcuts and silently downgrade the install. }
function InitializeSetup(): Boolean;
begin
  Result := True;
  if WizardSilent() then
    exit;
  if MsgBox('Installing will stop any running Connective (VPN disconnects). Continue?',
    mbConfirmation, MB_OKCANCEL) = IDCANCEL then
    Result := False;
end;

{ Downgrade guard: the app constant is not available in InitializeSetup
  (the wizard has not run yet; expanding it there aborts the
  installer), so check the chosen dir on the welcome/ready pages
  where WizardDirValue is known. Silent installs are checked in
  PrepareToInstall below. }
function DowngradeBlocked(Dir: String): Boolean;
var
  Installed: String;
begin
  Installed := ReadInstalledVersion(Dir);
  Result := (Installed <> '') and
    (CompareVersions(Installed, '{#AppVersion}') > 0);
  if Result and not WizardSilent() then
    MsgBox('A newer version (' + Installed + ') is already installed. '
      + 'This installer (' + '{#AppVersion}' + ') would downgrade it. '
      + 'Download the latest installer instead.',
      mbError, MB_OK);
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if (CurPageID = wpWelcome) or (CurPageID = wpReady) then
    Result := not DowngradeBlocked(WizardDirValue());
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Installed: String;
begin
  Result := '';
  if DowngradeBlocked(ExpandConstant('{app}')) then
  begin
    Result := 'A newer version is already installed; refusing to downgrade.';
    exit;
  end;
  { Capture the rollback anchor BEFORE [Files] overwrites
    current.txt: the version being replaced becomes previous.txt,
    so the updater's Rollback (and a failed health smoke) can
    return to it. Without this, installer upgrades left the anchor
    absent/stale and rollback was impossible. Fresh installs have
    no current.txt and write nothing. }
  Installed := ReadInstalledVersion(ExpandConstant('{app}'));
  if (Installed <> '') and (Installed <> '{#AppVersion}') then
    SaveStringToFile(ExpandConstant('{app}') + '\previous.txt', Installed, False);
end;

{ Delete one candidate data dir only when it really holds
  Connective state (marker files), never a bare same-named dir. }
procedure DeleteDataDirIfOurs(DataDir: String);
begin
  if DirExists(DataDir) and
     (FileExists(DataDir + '\settings.json') or
      FileExists(DataDir + '\servers.json') or
      FileExists(DataDir + '\subscriptions.json') or
      FileExists(DataDir + '\connectived.sock')) then
    DelTree(DataDir, True, True, True);
end;

{ The uninstaller runs ELEVATED: localappdata can resolve to the
  approving admin's profile instead of the app user's, deleting the
  wrong profile's data (or leaving the real data behind). Enumerate
  every loaded user hive's "Local AppData" (absolute paths from
  Shell Folders) plus the constant, and wipe each Connective data
  dir that actually holds Connective state. }
procedure DeleteAllConnectiveDataDirs();
var
  Idx: Integer;
  Names: TArrayOfString;
  LocalAppData: String;
begin
  DeleteDataDirIfOurs(ExpandConstant('{localappdata}\') + DataDirName);
  if RegGetSubkeyNames(HKEY_USERS, '', Names) then
    for Idx := 0 to GetArrayLength(Names) - 1 do
      if Pos('_Classes', Names[Idx]) = 0 then
        if RegQueryStringValue(HKEY_USERS,
            Names[Idx] + '\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders',
            'Local AppData', LocalAppData) then
          DeleteDataDirIfOurs(LocalAppData + '\' + DataDirName);
end;

{ Delete the launch-on-login Run value ("connective", written by
  launch_at_startup) from the current hive AND every loaded user
  hive — the uninstaller runs elevated, so HKCU alone is the ADMIN's
  hive and the real user's entry (pointing at the just-deleted
  versions\<ver>\connective.exe) would orphan forever. }
procedure DeleteAutostartRunValues();
var
  Idx: Integer;
  Names: TArrayOfString;
begin
  RegDeleteValue(HKEY_CURRENT_USER,
    'Software\Microsoft\Windows\CurrentVersion\Run', 'connective');
  if RegGetSubkeyNames(HKEY_USERS, '', Names) then
    for Idx := 0 to GetArrayLength(Names) - 1 do
      if Pos('_Classes', Names[Idx]) = 0 then
        RegDeleteValue(HKEY_USERS,
          Names[Idx] + '\Software\Microsoft\Windows\CurrentVersion\Run',
          'connective');
end;

{ Optional user-data wipe on uninstall. Default: preserved. Silent
  uninstalls never delete (automation owns the decision) — the prompt
  only appears in interactive uninstalls. (WizardIsTaskSelected must
  NOT be called here: it raises "Internal error ... during Uninstall".) }
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  RemoveData: Boolean;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    DeleteAutostartRunValues();
    RemoveData := False;
    if not WizardSilent then
      RemoveData := (MsgBox('Also remove your Connective user data?' + #13#10 +
        '(subscriptions, servers, settings in %LOCALAPPDATA%\Connective)',
        mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES);
    if RemoveData then
      DeleteAllConnectiveDataDirs();
  end;
end;
