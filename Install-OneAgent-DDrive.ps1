<#
.SYNOPSIS
    Installs Dynatrace OneAgent on Windows with ALL components (binaries, runtime
    data storage, and logs) placed on a non-default drive (default: D:\).

.DESCRIPTION
    Downloads the tenant-specific OneAgent Windows installer from the Deployment
    API (authenticated with a PaaS token) and performs a silent install that
    relocates every OneAgent directory onto the target drive:

        Program binaries        -> <Drive>\dynatrace\oneagent      (INSTALL_PATH)
        Runtime / captured data -> <Drive>\dynatrace\datastorage   (DATA_STORAGE)
        Logs                    -> <Drive>\dynatrace\log           (LOG_PATH)

    The three directories are created as SIBLINGS (never nested), per Dynatrace's
    requirement that the install, storage, and log directories be dedicated to
    OneAgent and not nested in one another.

    Parameter reference (docs.dynatrace.com - Customize OneAgent installation on Windows):
      INSTALL_PATH  install-time ONLY. Default %PROGRAMFILES%\dynatrace\oneagent.
                    Cannot be changed after install (Windows installer has no
                    modify/repair - you must uninstall + reinstall to move it).
      DATA_STORAGE  Default %PROGRAMDATA%\dynatrace\oneagent\datastorage.
                    Changeable post-install via: oneagentctl --set-data-storage
      LOG_PATH      Default %PROGRAMDATA%\dynatrace\oneagent\log.
                    Changeable post-install via: oneagentctl --set-log-path

.PARAMETER EnvironmentUrl
    Tenant base URL, e.g. https://abc12345.apps.dynatrace.com (Gen3/SaaS) or
    https://abc12345.live.dynatrace.com. Used to build the Deployment API URL.

.PARAMETER PaasToken
    PaaS token (scope: InstallerDownload) used to authenticate the download.

.PARAMETER TargetDrive
    Drive letter to install everything onto. Default 'D:'.

.EXAMPLE
    .\Install-OneAgent-DDrive.ps1 -EnvironmentUrl https://abc12345.apps.dynatrace.com `
        -PaasToken dt0c01.XXXX.YYYY -TargetDrive D: -HostGroup WINDOWS_PROD

.NOTES
    Run from an ELEVATED (Administrator) PowerShell session.
    Exit codes: 0 = success, 3010 = success but reboot required.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $EnvironmentUrl,
    [Parameter(Mandatory = $true)] [string] $PaasToken,
    [string] $TargetDrive = 'D:',
    [string] $BaseFolder  = 'dynatrace',
    [string] $HostGroup   = '',
    [string] $Arch        = 'x86',
    [string] $Flavor      = 'default',
    [string] $Version     = 'latest',
    [string] $DownloadUrl = '',
    [switch] $KeepInstaller
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# --- 0. Elevation check ------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This script must be run from an elevated (Administrator) PowerShell session.'
}

# --- Logging (transcript kept on the target drive-agnostic temp) ------------
$stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
$workDir = Join-Path $env:TEMP "oneagent-install-$stamp"
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
Start-Transcript -Path (Join-Path $workDir 'install-transcript.log') | Out-Null

try {
    # --- 1. Validate target drive -------------------------------------------
    $drive = $TargetDrive.TrimEnd('\')
    if ($drive -notmatch '^[A-Za-z]:$') { throw "TargetDrive must look like 'D:'. Got '$TargetDrive'." }
    if (-not (Test-Path "$drive\")) {
        throw "Target drive $drive\ does not exist on this host. Attach and initialize the data disk first."
    }
    Write-Host "Target drive $drive\ present."

    # --- 2. Compute sibling paths (never nested) ----------------------------
    $root        = Join-Path "$drive\" $BaseFolder
    $installPath = Join-Path $root 'oneagent'
    $dataPath    = Join-Path $root 'datastorage'
    $logPath     = Join-Path $root 'log'
    Write-Host "INSTALL_PATH : $installPath"
    Write-Host "DATA_STORAGE : $dataPath"
    Write-Host "LOG_PATH     : $logPath"

    # --- 3. Download installer ----------------------------------------------
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    if ([string]::IsNullOrWhiteSpace($DownloadUrl)) {
        $base = $EnvironmentUrl.TrimEnd('/')
        $DownloadUrl = "${base}/api/v1/deployment/installer/agent/windows/${Flavor}/${Version}?arch=${Arch}&flavor=${Flavor}"
    }
    $installer = Join-Path $workDir 'Dynatrace-OneAgent-Windows.exe'
    Write-Host "Downloading OneAgent installer..."
    Write-Host "  URL: $DownloadUrl"
    Invoke-WebRequest -Uri $DownloadUrl `
                      -Headers @{ Authorization = "Api-Token $PaasToken" } `
                      -OutFile $installer -UseBasicParsing
    Write-Host "Downloaded: $installer ($([math]::Round((Get-Item $installer).Length/1MB,1)) MB)"

    # --- 4. Verify installer Authenticode signature -------------------------
    $sig = Get-AuthenticodeSignature -FilePath $installer
    if ($sig.Status -ne 'Valid') {
        throw "Installer signature invalid (Status=$($sig.Status)). Aborting install."
    }
    Write-Host "Signature valid - signer: $($sig.SignerCertificate.Subject)"

    # --- 5. Build silent install arguments ----------------------------------
    $arguments = @(
        "INSTALL_PATH=`"$installPath`""
        "DATA_STORAGE=`"$dataPath`""
        "LOG_PATH=`"$logPath`""
    )
    if (-not [string]::IsNullOrWhiteSpace($HostGroup)) {
        $arguments += "--set-host-group=`"$HostGroup`""
    }
    $arguments += '--quiet'

    Write-Host "Launching installer:"
    Write-Host "  $installer $($arguments -join ' ')"
    $proc = Start-Process -FilePath $installer -ArgumentList $arguments -Wait -PassThru
    $code = $proc.ExitCode
    switch ($code) {
        0     { Write-Host 'Installer completed successfully (exit 0).' }
        3010  { Write-Warning 'Installer completed - REBOOT required (exit 3010).' }
        default { throw "Installer FAILED with exit code $code. Check $logPath\installer for the install log." }
    }

    # --- 6. Verify (filesystem + service are authoritative; ctl best-effort) -
    $ctl = Join-Path $installPath 'agent\tools\oneagentctl.exe'
    if (Test-Path $ctl) {
        Write-Host "`n=== oneagentctl ==="
        try { & $ctl --version } catch { Write-Warning "oneagentctl --version failed: $_" }
        foreach ($g in '--get-server','--get-tenant','--get-host-group') {
            try { Write-Host ("{0}: {1}" -f $g, (& $ctl $g 2>$null)) } catch {}
        }
    } else {
        Write-Warning "oneagentctl not found at $ctl - path relocation may have failed."
    }

    $svc = Get-Service -DisplayName 'Dynatrace OneAgent*' -ErrorAction SilentlyContinue
    if ($svc) { $svc | ForEach-Object { Write-Host ("Service '{0}': {1}" -f $_.DisplayName, $_.Status) } }
    else      { Write-Warning 'No Dynatrace OneAgent service found.' }

    Write-Host "`n=== Directory placement check ==="
    $allOnDrive = $true
    foreach ($p in @($installPath, $dataPath, $logPath)) {
        if (Test-Path $p) { Write-Host "OK       $p" }
        else { Write-Warning "MISSING  $p"; $allOnDrive = $false }
    }
    if ($allOnDrive) { Write-Host "`nSUCCESS: OneAgent installed entirely on $drive\" }
    else { throw "One or more OneAgent directories are not on $drive\ - review the install log." }
}
finally {
    if (-not $KeepInstaller) {
        Get-ChildItem $workDir -Filter *.exe -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Transcript + installer log dir: $workDir"
    Stop-Transcript | Out-Null
}
