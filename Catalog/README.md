# Application repository

This folder is a working, local application catalog. It can live in a separate Git repository. Clone that repository using your organization's normal authentication, check out a reviewed commit or tag, and select its `catalog.json` in the builder. The application does not store Git credentials or fetch a moving branch during a build.

The Windows packages install IIS, File Server, and Windows Server Backup. Ubuntu packages install curl and Nginx from the image's configured apt repositories. They do not configure websites, shares, data disks, certificates, or backup policies. Role presets select a starting package list that the administrator can customize.

Catalog schema version 1 now accepts optional `osType` metadata on packages and roles. Its exact values are `Windows` and `Linux`; omitting it preserves the original Windows behavior. A role and all its packages/dependencies must use the same OS. Windows packages use `.ps1` scripts; Linux packages use `.sh` scripts.

## Add a Windows application

1. Create a UTF-8 PowerShell script under `Scripts`. Use the Windows PowerShell 5.1 syntax available in Windows Server guests. `Examples/Install-ApprovedMsi.ps1.example` shows an MSI pattern and is deliberately excluded from the active catalog.
2. Make installation idempotent by detecting the exact installed version or MSI product code. Pin each installer to an immutable HTTPS URL and verify a separately approved SHA256 before executing it. Downloads, authentication, license handling, and detection logic belong in the reviewed package script.
3. Run unattended as `SYSTEM`. Throw on failure, check native process exit codes explicitly, and never restart the VM. The final success-stream object must be exactly this shape:

   ```powershell
   [pscustomobject]@{
       RebootRequired = $false
       Message = 'Approved application version installed.'
   }
   ```

   A native program's nonzero exit code does not automatically become a PowerShell exception. With `Start-Process -Wait -PassThru`, inspect `ExitCode` and throw for unsuccessful values. For MSI, accept `0` and `3010` with `/norestart REBOOT=ReallySuppress`; report `3010` as `RebootRequired = $true`. A reboot initiated by the installer violates this contract.

4. Calculate the script hash after its final edit:

   ```powershell
   Get-FileHash -LiteralPath .\Scripts\Install-ApprovedApp.ps1 -Algorithm SHA256
   ```

5. Add an entry to the `packages` array in `catalog.json`:

   ```json
   {
     "id": "approved-app",
     "name": "Approved application",
     "description": "Installs the organization-approved application release.",
     "version": "1.2.3",
     "script": "Scripts/Install-ApprovedApp.ps1",
     "sha256": "REPLACE_WITH_THE_64_CHARACTER_SCRIPT_HASH",
     "dependsOn": [],
     "enabled": true
   }
   ```

6. Add its ID to a role's `packageIds`, or select it individually in the GUI. A dependency is another package ID in `dependsOn`. Dependencies are installed first and only once.
7. Review, test in a disposable VM, and commit the script and manifest together. Keep `.gitattributes` so Git checkouts preserve the exact script bytes. Recalculate the manifest hash after any script or line-ending change.

Only relative script paths inside the catalog are accepted; parent traversal, absolute paths, and directory links/reparse points are rejected. IDs must use lowercase letters, digits, and hyphens, begin with a letter, and be at most 32 characters. The runner supports up to 20 selected packages including dependencies.

## Add an Ubuntu application

Create a UTF-8 `.sh` script without a BOM, using LF line endings, and add `"osType": "Linux"` to its catalog entry. Calculate its SHA256 with `Get-FileHash` as above. Preserve `.gitattributes` to avoid Windows checkouts changing the script bytes. The script runs in a separate Bash process with `set -Eeuo pipefail`, as root, and must exit nonzero on failure. Never reboot from a package script.

The script's final output line must be exactly one `ASB_PACKAGE_RESULT:` marker followed by a JSON object with a boolean `rebootRequired` and string `message`:

```bash
#!/bin/bash
set -Eeuo pipefail
# Detect/configure the approved application here; fail if any required step fails.
printf '%s\n' 'ASB_PACKAGE_RESULT:{"rebootRequired":false,"message":"Approved application is installed."}'
```

The runner also checks `/var/run/reboot-required` and reports a required restart without initiating it. Package output is retained in `/var/log/azure-server-builder`; scripts should not print secrets. The runner explicitly enters `/bin/bash` even when Azure invokes the outer script with `/bin/sh`.

The Ubuntu guest must provide Bash, Python 3, and cloud-init. Before running any selected packages, the runner waits up to 15 minutes for `cloud-init status --wait --long` and requires a clean exit. An exit code of 2 indicates degraded completion and is treated as a preflight failure; inspect the cloud-init log before retrying. This follows [cloud-init's documented status codes](https://docs.cloud-init.io/en/latest/explanation/failure_states.html).

Bundled apt scripts wait for package locks, retry failed operations three times, and leave package-manager locks intact. They install missing packages without upgrading an already installed version. Nginx depends on `ubuntu-base-tools`, checks its configuration, and enables/starts its service. Its website and network exposure still require administrator configuration. The manifest's `version` is the installation recipe version; Ubuntu package versions depend on the configured repositories. For reproducible application versions, adapt your reviewed scripts to an approved snapshot repository and exact package versions.

Ubuntu role presets are `ubuntu-general`, `ubuntu-web`, and `ubuntu-custom`. `ubuntu-web` selects Nginx and automatically includes `ubuntu-base-tools`. Cross-OS role references and dependencies are rejected when loading the catalog; choosing a Windows package for a Linux build is also rejected before generating the runner.

## Trust and credentials

Catalog scripts run as `SYSTEM` on Windows and root on Ubuntu. A matching hash detects changed bytes; it does not establish that an author or script is trustworthy. Review and protect the repository and its release commits. Hashes are checked when loading the catalog and again against the exact bytes embedded in the deployment script.

Do not put passwords, access tokens, SAS URLs, or license secrets in scripts, manifests, installer arguments, or status messages. The generated script and guest logs are not a secret store. Private binary repositories require organization-specific authentication in the package script, such as a VM managed identity with narrowly scoped artifact access. That integration is not provided by the sample MSI template.

## Results and limits

Packages run sequentially; the first failure stops installation and marks the remaining packages skipped. The builder reports a required reboot and leaves restarting to the administrator. Windows transcripts and JSON results are written to `%ProgramData%\AzureServerBuilder\Logs`; Ubuntu uses `/var/log/azure-server-builder`. The final `ASB_RESULT:` marker contains compact JSON encoded as Base64, including all package IDs and `succeeded`, `failed`, or `skipped` statuses. Package messages in that marker may be truncated or omitted to fit Azure's output limit; inspect guest logs for detail.

Azure Action Run Command has a 90-minute execution limit and returns only the last 4,096 output bytes. It runs as `SYSTEM`, requires a ready VM agent and outbound connectivity, and cannot cancel a running script. Keep packages unattended and short enough to fit the combined limit. See [Microsoft's Action Run Command documentation](https://learn.microsoft.com/en-us/azure/virtual-machines/windows/run-command).

The offline package tests validate dependency handling, tamper detection, failure reporting, output limits, and feature-script idempotence using mocks. They do not install Windows features or software. In the development environment, guest execution was tested under PowerShell 7; Windows PowerShell 5.1 execution was blocked by local authorization policy. The generated runner uses 5.1-compatible syntax but still requires validation in a disposable Windows Server VM before production use. A junction rejection test is skipped where the environment denies creation of directory junctions.

`Tests/Test-LinuxRunner.ps1` requires Git Bash and a local Python 3 interpreter on the Windows test workstation. It discovers common Git installations and `python3.exe`/`python.exe`, excluding Windows Store shims; explicit `-BashPath` and `-PythonPath` paths override discovery. These tools are test dependencies, not dependencies of the Windows GUI. The test syntax-checks the actual apt scripts and executes temporary synthetic packages, including the full `/bin/sh` to Bash wrapper. Root identity, cloud-init, the log directory, and the reboot marker are replaced only in the temporary test harness; the production runner has no environment-variable bypasses for those checks. No apt commands are executed on the workstation.

Linux tests exercise status/error handling under Git Bash and native Windows Python. They do not verify Ubuntu apt, systemd, VM-agent behavior, or real root permissions. The Linux runner imposes an 80-minute total deadline and stops a timed-out command's process group; validate those Linux-specific behaviors and the application installation in a disposable Ubuntu Azure VM before production use.
