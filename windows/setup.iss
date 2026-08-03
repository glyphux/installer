; ============================================================================
; Glyphux graphical installer (I6) — Inno Setup 6.
;
; THIS IS A THIN WRAPPER, deliberately. It packages the SAME engine the CLI
; uses (windows/install.ps1 + launcher/launcher.ps1) and executes it. There
; is NO download/verify/extract/install logic in this file: the engine is
; the single source of truth for the transactional install, artifact
; verification (manifest + checksums), zip-slip-safe extraction, rollback,
; state, and the Start Menu shortcut.
;
; Same locked decisions as the engine: per-user, NO admin, NO service.
; Installs to %LOCALAPPDATA%\Programs\Glyphux.
;
; Version is injected by the build (ISCC /DVersion=<bare-semver>, read from
; the repo VERSION file). It is NEVER hardcoded here, so a stale setup
; cannot be built silently. The #error below makes a missing Version a hard
; build failure instead of a silent unknown-version artifact.
;
; Engine failures are NEVER silent: the engine runs from a [Code] step, its
; exit code is checked (ResultCode <> 0), an error dialog is shown naming
; the failure and pointing at the install log, and the wizard ABORTS (does
; not present a "Setup completed" success). There is deliberately NO [Run]
; engine entry (Inno [Run] ignores the exit code).
; ============================================================================

#ifndef Version
  #error "Version is undefined. Build with: ISCC /DVersion=<bare semver from the repo VERSION file> windows/setup.iss"
#endif

[Setup]
; Stable, human-pinned GUID (a per-build random GUID would break upgrades).
AppId={{B1E7C4F2-5A9D-4C3E-9F8B-2E6D1A5B3C4D}
AppName=Glyphux
AppVersion={#Version}
AppVerName=Glyphux {#Version}
; Per-user install — the same location the engine uses. No admin, no service.
DefaultDirName={localappdata}\Programs\Glyphux
DefaultGroupName=Glyphux
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
InstallMode=peruser
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\build\setup
OutputBaseFilename=Glyphux-Setup-{#Version}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ShowLanguageDialog=no
VersionInfoVersion={#Version}.0
VersionInfoCompany=Glyphux
VersionInfoDescription=Glyphux installer
UninstallDisplayName=Glyphux
; Signing is strictly OPT-IN via a preprocessor guard: the release build
; passes /DSignTool="...signtool command..." from secrets. No cert path is
; hardcoded here; without the define the setup is built unsigned.
#ifdef SignTool
SignTool={#SignTool}
#endif

[Files]
; The ENGINE payload is packaged — never reimplemented in this script.
Source: "install.ps1"; DestDir: "{app}\windows"; Flags: ignoreversion
Source: "..\launcher\launcher.ps1"; DestDir: "{app}\launcher"; Flags: ignoreversion
; The pinned release public key, only when a release build opts in
; (/DIncludeReleaseKey=1). SX-3: a key-bundled setup must pair ONLY with a
; genuinely signed core release — the release pipeline MUST set the signing secrets (and /DSignTool) whenever
; /DIncludeReleaseKey=1 is passed. If the core manifest is unsigned, the
; engine fails closed ("unsigned release not permitted ...") and SX-1's
; [Code] dialog surfaces that failure instead of a "silently succeeded"
; install; absent signature-with-key is refused the same way ("release is
; signed but no pinned public key is installed").
#ifdef IncludeReleaseKey
Source: "..\keys\release-pubkey.asc"; DestDir: "{app}\keys"; Flags: ignoreversion
#endif

[Code]
// SX-1: run the REAL engine from [Code] so setup can SEE its exit code.
// [Run] is deliberately not used for the engine — it ignores the exit code
// and would report a "successful" wizard for a failed install.
procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  EngineMsg: String;
begin
  { The engine has to run AFTER the payload files are in {app}. }
  if CurStep <> ssPostInstall then
    Exit;

  if Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
          '-NoProfile -ExecutionPolicy Bypass -File "' +
          ExpandConstant('{app}\windows\install.ps1') +
          '" -Quiet -Channel stable',
          '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
  begin
    if ResultCode <> 0 then
    begin
      EngineMsg := 'Glyphux could not be installed: the install engine exited ' +
                   'with code ' + IntToStr(ResultCode) + '. See the install log ' +
                   'under %LOCALAPPDATA%\Glyphux\logs, or uninstall and reinstall.';
      SuppressibleMsgBox(EngineMsg, mbCriticalError, MB_OK, MB_OK);
      RaiseException('Glyphux engine failed (exit code ' +
                     IntToStr(ResultCode) + ') — installation aborted.', erInternalError);
    end;
  end
  else
  begin
    EngineMsg := 'Glyphux could not be installed: the engine could not be ' +
                 'started. See the install log under %LOCALAPPDATA%\Glyphux\logs.';
    SuppressibleMsgBox(EngineMsg, mbCriticalError, MB_OK, MB_OK);
    RaiseException('Glyphux engine could not be started ' +
                   '— installation aborted.', erInternalError);
  end;
end;

[UninstallRun]
; SX-2: uninstall OWNERSHIP. Control-Panel uninstall only removes the {app}
; wrapper payload; the engine's versions\, 'current' junction, its
; state/current.json and the Start Menu shortcut live in the app root and
; would otherwise ORPHAN the running install. So run the engine's own
; uninstall first: it stops the daemon, removes the shortcut, the current
; link, and the whole app root (versions\ + state.json + current.json), and
; PRESERVES user data (%LOCALAPPDATA%\Glyphux) by default (the engine only
; removes data with -RemoveData). Whatever remains of the {app} payload is
; then removed by Inno's own uninstall file handling.
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; \
  Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\windows\install.ps1"" -Uninstall"; \
  Flags: runhidden waituntilterminated