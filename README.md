# OneAgent — install everything on the D:\ drive (Windows)

Silent Windows OneAgent install that relocates **binaries, runtime data, and logs** off the
default `C:` locations and onto a target drive (default `D:`).

- **Script:** `Install-OneAgent-DDrive.ps1`
- **Status:** ✅ Validated end-to-end on a Windows Server 2022 VM (see [Validation](#validation)).

---

## Quick install (one-liner)

For a fast, interactive install on modern Windows Server (2019/2022), the whole thing is a single
**elevated** PowerShell line — download the tenant installer, then run it with all paths on `D:`:

```powershell
[Net.ServicePointManager]::SecurityProtocol='Tls12'; $t='dt0c01.XXXX.YYYY'; $u='https://<envid>.dynatrace.com'; iwr "$u/api/v1/deployment/installer/agent/windows/default/latest?arch=x86&flavor=default" -Headers @{Authorization="Api-Token $t"} -OutFile "$env:TEMP\oa.exe" -UseBasicParsing; Start-Process "$env:TEMP\oa.exe" -ArgumentList 'INSTALL_PATH="D:\dynatrace\oneagent"','DATA_STORAGE="D:\dynatrace\datastorage"','LOG_PATH="D:\dynatrace\log"','--quiet' -Wait
```

Set `$t` (PaaS token, `InstallerDownload` scope) and `$u` (env URL — see the [Gen3 host note](#-gen3--grail-download-host-note)).
The `--quiet` install is exactly the one the full script runs.

**Use the one-liner** for quick/interactive installs. **Use `Install-OneAgent-DDrive.ps1`** for
repeatable or customer-facing rollouts — it adds an elevation check, installer signature
verification, TLS 1.2 for older hosts, exit-code handling (`3010` = reboot required), and a check
that the files actually landed on `D:`. Same install, more guardrails.

---

## What it does

Downloads the tenant-specific OneAgent Windows installer from the Deployment API (PaaS token)
and runs a silent install with all three relocatable directories placed as **siblings** under
`<Drive>\dynatrace\`:

| OneAgent directory | Installer parameter | Lands at (default drive `D:`) |
|---|---|---|
| Program binaries | `INSTALL_PATH` | `D:\dynatrace\oneagent` |
| Runtime / captured data | `DATA_STORAGE` | `D:\dynatrace\datastorage` |
| Logs | `LOG_PATH` | `D:\dynatrace\log` |

They are kept as siblings (never nested) because Dynatrace requires the install, storage, and log
directories to be dedicated to OneAgent and not nested in one another.

## Requirements

- Run from an **elevated (Administrator)** PowerShell session.
- The **target drive must already exist** on the host (the script fails fast if `D:\` is absent).
- A **PaaS token** with a single scope: **`InstallerDownload`** (shown in the token UI as
  *"PaaS integration — Installer download"*).

## Usage

```powershell
.\Install-OneAgent-DDrive.ps1 `
    -EnvironmentUrl https://<envid>.dynatrace.com `
    -PaasToken      dt0c01.XXXX.YYYY `
    -TargetDrive    D: `
    -HostGroup      WINDOWS_PROD
```

### Parameters

| Parameter | Default | Notes |
|---|---|---|
| `-EnvironmentUrl` | *(required)* | Tenant env URL used to build the download URL. **See the Gen3 host note below.** |
| `-PaasToken` | *(required)* | Token with `InstallerDownload` scope. |
| `-TargetDrive` | `D:` | Any existing drive letter. |
| `-BaseFolder` | `dynatrace` | Top folder under the drive. |
| `-HostGroup` | *(none)* | Optional OneAgent host group. |
| `-Arch` / `-Flavor` / `-Version` | `x86` / `default` / `latest` | Deployment API selectors. |
| `-DownloadUrl` | *(auto)* | Full installer URL override (bypasses URL construction). |
| `-KeepInstaller` | off | Keep the downloaded `.exe` after install. |

The script verifies the installer's Authenticode signature before running it, checks the exit code
(`0` = success, `3010` = success + reboot required), and confirms all three directories actually
landed on the target drive.

---

## ⚠️ Two things to know before you deploy

**1. "Everything on D:" covers the parts that matter — but not literally 100%.**
The three *relocatable, growth* directories (binaries / data / logs) move to `D:` cleanly, and
`C:\Program Files\dynatrace` ends up empty. However, OneAgent **always keeps a small (~5–6 MB)
fixed footprint at `C:\ProgramData\dynatrace`** — agent config/state (`installation.conf`,
`deployment.conf`, `agent.state`, …) and host-metadata enrichment files. These are **not**
controlled by `INSTALL_PATH` / `DATA_STORAGE` / `LOG_PATH`; they live at a well-known OS path by
design so other processes and SDKs can find them. If the requirement is literally "zero bytes on
C:", that is not achievable. If it's "keep the large/growing data off C:", this delivers that.

**2. `INSTALL_PATH` is install-time only, and the Windows installer has no modify/repair.**
To relocate the **binaries** later you must uninstall + reinstall (or install a newer version over
the top). `DATA_STORAGE` and `LOG_PATH` *can* be moved after install via
`oneagentctl --set-data-storage` and `oneagentctl --set-log-path`.

## 📌 Gen3 / Grail download-host note

For Gen3 (Grail) tenants the installer is served from the **classic environment host, not the
`apps.` host**. Passing the `apps.` URL returns HTTP 404 with a pointer to the right host.

- ❌ `https://<envid>.apps.dynatrace.com/api/v1/deployment/...` → 404
- ✅ `https://<envid>.dynatrace.com/api/v1/deployment/...`

Example: for env id `abc12345`, use `-EnvironmentUrl https://abc12345.dynatrace.com` (not
`abc12345.apps.dynatrace.com`). SaaS `*.live.dynatrace.com` tenants use their normal env URL.

Source: Dynatrace docs — *Customize OneAgent installation on Windows*
(`INSTALL_PATH`, `DATA_STORAGE`, `LOG_PATH`; dirs must be dedicated and non-nested).

---

## Validation

Tested end-to-end against a lab tenant on a throwaway Azure VM (Windows Server 2022,
`Standard_D2s_v5` — a no-temp-disk size so `D:` was a real attached data disk, not the ephemeral
temp disk). The VM and all resources were torn down after the test.

| Check | Result |
|---|---|
| Installer download (PaaS token) | ✅ 127.8 MB, signature verified (`CN=Dynatrace LLC`) |
| Silent install exit code | ✅ `0` |
| `INSTALL_PATH` binaries | ✅ `D:\dynatrace\oneagent` — and **absent** from `C:\Program Files\dynatrace` |
| `DATA_STORAGE` | ✅ `D:\dynatrace\datastorage` |
| `LOG_PATH` | ✅ `D:\dynatrace\log` |
| Total footprint on `D:` | ~640 MB |
| Fixed footprint on `C:\ProgramData\dynatrace` | ~5.7 MB (config/state + enrichment — see caveat #1) |
| Service `Dynatrace OneAgent` | ✅ Running |
| Tenant + host-group applied | ✅ correct tenant, host group set |

**Bug found & fixed during testing:** the download-URL line originally read `...$Version?arch=...`,
which PowerShell parsed as a single variable name `Version?arch` (StrictMode then aborted the run
before download). Fixed by brace-delimiting the variables
(`${Version}?arch=${Arch}&flavor=${Flavor}`). The shipped script is the corrected, re-verified
version.
