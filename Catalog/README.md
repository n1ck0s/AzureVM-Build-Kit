# Application repository

This folder is a working, local application catalog. It can live in a separate Git repository. Clone that repository using your organization's normal authentication, check out a reviewed commit or tag, and select its `catalog.json` in the builder. The application does not store Git credentials or fetch a moving branch during a build.

The included packages install Windows Server roles/features: IIS, File Server, and Windows Server Backup. They do not configure websites, shares, data disks, certificates, or backup policies. Role presets select a starting package list that the administrator can customize.

## Add an application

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

Only relative `.ps1` paths inside the catalog are accepted; parent traversal, absolute paths, and directory links/reparse points are rejected. IDs must use lowercase letters, digits, and hyphens, begin with a letter, and be at most 32 characters. The runner supports up to 20 selected packages including dependencies.

## Trust and credentials

Catalog scripts run with local system privileges in the new VM. A matching hash detects changed bytes; it does not establish that an author or script is trustworthy. Review and protect the repository and its release commits. Hashes are checked when loading the catalog and again against the exact bytes embedded in the deployment script.

Do not put passwords, access tokens, SAS URLs, or license secrets in scripts, manifests, installer arguments, or status messages. The generated script and guest logs are not a secret store. Private binary repositories require organization-specific authentication in the package script, such as a VM managed identity with narrowly scoped artifact access. That integration is not provided by the sample MSI template.

## Results and limits

Packages run sequentially; the first failure stops installation and marks the remaining packages skipped. The builder reports a required reboot and leaves restarting to the administrator. Full transcripts and JSON results are written to `%ProgramData%\AzureServerBuilder\Logs` on the VM. The final `ASB_RESULT:` marker contains compact JSON encoded as Base64, including all package IDs and `succeeded`, `failed`, or `skipped` statuses. Package messages in that marker may be truncated or omitted to fit Azure's output limit; inspect guest logs for detail.

Azure Action Run Command has a 90-minute execution limit and returns only the last 4,096 output bytes. It runs as `SYSTEM`, requires a ready VM agent and outbound connectivity, and cannot cancel a running script. Keep packages unattended and short enough to fit the combined limit. See [Microsoft's Action Run Command documentation](https://learn.microsoft.com/en-us/azure/virtual-machines/windows/run-command).

The offline package tests validate dependency handling, tamper detection, failure reporting, output limits, and feature-script idempotence using mocks. They do not install Windows features or software. In the development environment, guest execution was tested under PowerShell 7; Windows PowerShell 5.1 execution was blocked by local authorization policy. The generated runner uses 5.1-compatible syntax but still requires validation in a disposable Windows Server VM before production use. A junction rejection test is skipped where the environment denies creation of directory junctions.
