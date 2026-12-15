# Azure VM Build Kit

Built by Nick Pylarinos.

A PowerShell/WPF desktop application for defining a Windows Server or Ubuntu Server LTS VM, selecting a server function and approved application packages, reviewing Azure changes, and deploying the build.

**Status:** the desktop UI and offline tests have been exercised. Live authentication, Azure template validation, VM deployment and real Windows/Ubuntu application installation have **not** been tested against an Azure subscription. Start with an isolated development resource group.

## Set up PowerShell 7

Double-click **`Start-Builder.cmd`** on the Windows admin workstation. The launcher looks for stable PowerShell 7.2 or later on PATH and in the standard installation directories. If it finds a compatible runtime, it opens the builder. Otherwise, it offers to download and install **Microsoft PowerShell 7 LTS**. You can decline and exit, or accept and continue into the builder once setup finishes. If Windows requests a restart, restart when convenient and run the launcher again.

You can also run the setup directly, without having PowerShell 7 installed:

```bat
Install-PowerShell7.cmd
```

To **download the verified installer without installing it**:

```bat
Install-PowerShell7.cmd -DownloadOnly
```

For another destination:

```bat
Install-PowerShell7.cmd -DownloadOnly -DestinationDirectory "C:\Installers\PowerShell"
```

Setup runs in PowerShell 7 or the Windows PowerShell 5.1 included with Windows. It checks Microsoft's release metadata for the latest PowerShell 7 LTS with an MSI for the workstation's architecture (x64 or ARM64). It verifies the file against the published SHA-256 digest and checks its Microsoft Authenticode signature before reporting a successful download. [Microsoft installation documentation](https://learn.microsoft.com/en-us/powershell/scripting/install/install-powershell-on-windows)

Setup prints the verified installer's full path. Each download gets a unique filename under `%LOCALAPPDATA%\AzureServerBuilder\Downloads` by default. Use `-DownloadOnly` to save an MSI even when PowerShell 7 is already installed.

Downloading requires access to the official PowerShell GitHub repository and its release assets. Installing may prompt for Windows administrator approval. If workstation policy blocks local scripts, use your organisation's approved software distribution channel or the manual MSI download in Microsoft's instructions above.

For unattended launcher checks, `Start-Builder.cmd -NonInteractive` returns an error instead of prompting or installing when a compatible runtime is missing. To inspect setup actions without downloading or installing, run `Install-PowerShell7.cmd -WhatIf`.

## Start the offline demo

Requires Windows and PowerShell **7.2 or later**, launched in STA mode. Windows PowerShell 5.1 is not the desktop application's runtime.

Run the launcher from this folder:

```powershell
.\Start-Builder.cmd -Demo
```

Or:

```powershell
pwsh -NoProfile -STA -File .\Start-AzureVMBuildKit.ps1 -Demo
```

The demo uses clearly marked sample inventory. Authentication, Azure preview and deployment are disabled. You can explore the GUI, choose a role and packages, and export a build plan. Demo subscription and subnet IDs are placeholders.

![Desktop preview](docs/preview.png)

![Ubuntu Server LTS preview](docs/preview-ubuntu.png)

## Connect to Azure

Open the kit with `Start-Builder.cmd` and select **Connect to Azure**. It checks the workstation for `Az.Accounts`, `Az.Resources`, `Az.Compute`, and `Az.Network`. If any are missing, the app lists them and offers to install them from PowerShell Gallery for your Windows account. Select **Yes** to install them and continue to sign-in. The **Activity** tab shows progress. When all four are already available, the app goes straight to sign-in.

You can also set up the modules from PowerShell 7 before opening the GUI. Use `-WhatIf` to list the proposed installs.

```powershell
.\Install-Prerequisites.ps1
```

If a download fails, the error identifies the module. After resolving the issue, select **Connect to Azure** or rerun the script. Setup checks again and installs the remaining modules. The offline demo runs without Az modules or Gallery access.

1. Select **Connect to Azure**. Interactive browser authentication supports your account's MFA requirements. For device authentication, tick **Device login** first and follow instructions in **Activity**.
2. Select a subscription, existing resource group, region, compatible VM size and existing subnet.
3. Select **Windows Server** or **Ubuntu Server LTS**, then the server image. Enter the server name, local administrator, disk configuration and ownership tags. Windows requires a password; Ubuntu requires an SSH public key.
4. In **Data disks**, optionally add one row per new disk and choose whether to format it.
5. In **Applications**, open a reviewed catalogue from your Git checkout, select a server function, and adjust the package checkboxes. Only profiles and packages for the selected operating system appear. Dependencies are added automatically and displayed in installation order in the build review.
6. In **Review**, select **Check cost and quota** to compare sizes, or select **Validate + Azure preview** for the full build. A successful preview shows the cost estimate, available vCPU quota, and ARM What-If results.
7. Review the changes, then select **Deploy reviewed build** and confirm the specific VM, resource group, region and subscription. This creates billable resources. Changes to the configuration invalidate the preview.
8. Keep the application open during deployment. **Activity** records progress and the final result. A required reboot is reported for you to schedule; package scripts must not initiate one.

The Azure identity needs sufficient permissions to read inventory, validate/preview deployments, create the VM/NIC/NSG/disk and managed identity, join the selected subnet, and execute VM Run Command. Resource-group Contributor plus suitable subnet permissions is a common starting point; your administrator should scope access according to policy. The app does not grant itself access or register providers automatically. Ensure Microsoft.Compute and Microsoft.Network are registered in the subscription.

### Data disks

Choose **Add disk** and set a capacity of 1–32,767 GiB and Standard SSD or Premium SSD (LRS). Row order assigns LUNs starting at zero. Removing a row edits the plan only. Preview checks the VM SKU limit, Premium SSD support and resource names. New disks use `<vm>-data-<lun>` and no host caching.

| Target | What happens during deployment |
| --- | --- |
| Blank | Attach a new empty disk without guest changes. |
| Windows letter such as `E` | Create a GPT partition, format NTFS and assign an unused letter from E through Z. Automatic setup requires Azure SCSI port 2, target 0. Use attachment only for NVMe or other mappings. |
| Ubuntu path such as `/data/files` | Format the whole disk as ext4 and mount it by UUID at boot using `/etc/fstab` with `nofail`. Choose a single directory below `/data`, `/srv` or `/mnt`. Azure LUN links must be available in the guest. |

Switching OS clears targets. The kit verifies Azure disk IDs, LUNs, sizes and storage types before requesting guest changes. It checks all selected devices before formatting and stops if a disk is ambiguous, in use or already initialized. If setup fails, applications do not run. Earlier volumes may already be formatted. Inspect the report and guest before taking further action. Existing disks cannot be selected, resized or deleted from the kit.

New GUI plans use schema 3 and store size, type and target per disk. Earlier plans load without data disks. HTML and JSON reports list disk names, LUNs, requested settings and status. **Attached** indicates a successful ARM deployment. **Ready** also requires guest confirmation.

### Cost and quota checks

After selecting a subscription, region, VM size, OS and disk, open **Review → Check cost and quota**. You can compare configurations before entering guest credentials. Changing the build clears the previous result.

The monthly estimate uses public USD pay-as-you-go rates for one VM running 730 hours plus the OS disk and all configured data disks. Windows Server uses the Windows compute rate and Ubuntu uses the base VM rate. Disk capacity rounds up to the billed tier (for example, a 129 GiB Premium SSD uses P15 at 256 GiB). The estimate excludes discounts, reservations, tax, network traffic, disk transactions, backup, and other services. When a price is unavailable or ambiguous, the kit shows the available component and marks the total unavailable. [Azure Retail Prices API](https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices)

The kit reads current usage and limits for **total regional vCPUs** and **the selected VM size family** in the chosen subscription. Either quota falling short blocks preview and deployment. The kit checks quota again before creating resources. Missing quota records or denied usage reads appear as unavailable, and Azure template validation still runs. Quota results are a snapshot. Azure also checks physical capacity at allocation time. [Azure vCPU quotas](https://learn.microsoft.com/en-us/azure/virtual-machines/quotas)

## What the application creates

| Setting | Behavior |
| --- | --- |
| Operating system | Windows Server 2022/2025 Datacenter or Ubuntu Server 24.04/26.04 LTS, x64 Generation 2 |
| Authentication | Windows administrator password; Ubuntu RSA (2048+ bit) or ED25519 public key with SSH password authentication disabled |
| Placement | Selected subscription, existing resource group and region; regional VM, no availability zone selection |
| VM sizes | Loaded from Azure; region restrictions, Generation 2, architecture and Trusted Launch compatibility are checked |
| Network | New private NIC on an existing same-region, same-subscription subnet; no public IP |
| Security | Trusted Launch, Secure Boot, vTPM, system-assigned managed identity, NIC NSG denying Internet inbound |
| Updates | Windows automatic OS patch mode; Ubuntu uses its image's update configuration; managed boot diagnostics |
| Storage | Standard SSD or compatible Premium SSD OS disk; minimum 127 GiB Windows / 30 GiB Ubuntu; optional new managed data disks |
| Installation | Reviewed PowerShell/Bash scripts sent through Azure Run Command; no inbound PowerShell, RDP or SSH needed for installation |
| Plans | Schema v2 JSON with operating system, image and Ubuntu public key; no passwords or private keys; existing v1 Windows plans remain importable |

Your existing Bastion, VPN or private network provides administrative access. The application does not create an outbound path. Your subnet needs suitable NAT, firewall or other egress for the Azure VM agent/Run Command and any installer downloads. NSG defaults still permit VirtualNetwork traffic; adapt network policy to your organization's requirements.

VM, NIC, NSG, OS disk and data disk names must be unused. The app refuses detected collisions and What-If modifications/deletions. Incremental ARM deployment is used, with a fresh preflight immediately before creation. Concurrent changes by other tools can still race with validation.

The image version currently resolves to `latest`; an exported plan is a configuration recipe, not a fully immutable image/package lock. For identical rebuilds, retain the reviewed Git commit and extend the template to pin an exact image version.

## Ubuntu Server LTS

Choose **Ubuntu Server LTS** in Infrastructure. The initial image selection is Ubuntu 24.04 LTS; Ubuntu 26.04 LTS is also available. The application uses Canonical's standard AMD64 Gen2 images, not Ubuntu Pro:

| Image | Azure image URN |
| --- | --- |
| Ubuntu 24.04 LTS | `Canonical:ubuntu-24_04-lts:server:latest` |
| Ubuntu 26.04 LTS | `Canonical:ubuntu-26_04-lts:server:latest` |

Azure preview checks the selected image's availability in your region. Both paths retain the same private networking, managed identity, Trusted Launch and collision checks as Windows.

Paste a single-line **public** key or select **Load .pub file**. RSA keys must be at least 2048 bits; ED25519 keys are also supported. The application validates the SSH key's encoded structure and rejects private-key text. Keep the corresponding private key on your own computer; it is never requested. A public key is included in exported Ubuntu plans. The conservative 15-character server-name limit is shared by both operating systems; Ubuntu usernames must use lowercase Linux-compatible names.

If you need a new key pair, create one yourself with an SSH client and retain its private key securely, for example:

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\azure-builder"
```

Load only the resulting `azure-builder.pub`. Use an unused filename when generating keys. Private access is still required for an interactive SSH connection. The builder does not add public SSH access.

Ubuntu packages run as root using **RunShellScript**, after waiting for cloud-init to finish. They require outbound access to your configured Ubuntu package repositories. They do not reboot the VM; a reboot requirement is reported in the result. The supplied packages install the versions selected by the guest's configured apt repositories; they are not binary-version locks.

## Git package repository

The `Catalog` directory can live in this repository or a separate Git repository. Use your normal authenticated Git client to clone/check out a reviewed commit. In the GUI, use **Open catalogue** to select its `catalog.json`, or start with:

```powershell
pwsh -STA -File .\Start-AzureVMBuildKit.ps1 -CatalogPath C:\Repos\server-packages\catalog.json
```

The GUI reads a local Git checkout. It does not perform Git login, pull, push or approval operations. After updating the checkout, reopen the catalogue. Package scripts are SHA-256 checked when loaded and again before Azure resources are created. Hashes detect changes; they do not establish publisher trust. Keep catalogue changes under normal code review and repository access controls.

Bundled packages:

- **IIS Web Server:** installs IIS and management tools. Sites and certificates are separate configuration.
- **Windows File Server:** installs the File Server role. Configure data disks on their own tab. Shares and ACLs require separate configuration.
- **Windows Server Backup:** installs the feature. Backup destinations, policies and schedules are separate configuration.
- **Ubuntu Nginx:** installs the Nginx web server. Sites, TLS certificates and workload-specific network rules require separate configuration.
- **Ubuntu base tools:** installs the common command-line tools defined in its reviewed package script.

Server functions include Windows general purpose/web/file/custom and Ubuntu general purpose/web/custom. Changing operating systems resets the package selection and authentication controls to avoid carrying incompatible settings across. See [Catalog/README.md](Catalog/README.md) for adding internal applications, dependencies, role profiles and a pinned MSI installer. The MSI template is deliberately excluded from the active catalogue until configured and reviewed.

Windows packages execute as SYSTEM using Windows PowerShell 5.1. Ubuntu packages execute as root using Bash and the standard Ubuntu image's Python 3 runtime for structured results. All packages must be noninteractive and idempotent and must not reboot. Existing catalogues without `osType` continue to mean Windows; Linux packages and roles declare `"osType": "Linux"`. Cross-OS selections and dependencies are rejected. Scripts and the catalogue must contain no passwords, SAS tokens, repository credentials or license secrets. For private binary storage, implement managed-identity retrieval with appropriate RBAC and network access; that integration is not included in this version.

## Plans, logs and recovery

### As-built reports

After each confirmed deployment attempt, the kit saves `build.html` and `build.json` together in a new folder under `%LOCALAPPDATA%\AzureVMBuildKit\Reports` on the admin workstation. In **Activity**, select **Open build report** to open the latest report from this session. The HTML file is self-contained and printable. Use its JSON sibling for automation. Direct callers of `Invoke-BuilderDeployment` can set `-ReportDirectory`. Previews, cancelled confirmations and `-WhatIf` do not create reports.

The report records UTC times, the ARM deployment identifier when submitted, requested configuration, observed infrastructure, and each resolved package's outcome. A failed guest installation after VM creation is recorded as **Partially completed**. A missing guest result leaves package status **Unverified**. After an ARM failure the kit checks the operation history for confirmed resource creations. Fields with unavailable evidence are blank in HTML and null in JSON. The GUI also records the retail estimate and quota snapshot displayed at approval. Exit codes appear when supplied by the package runner. Reports are written when the deployment attempt finishes or raises an error; ending the process can interrupt reporting.

The report schema excludes administrator usernames and passwords, SSH public and private keys, tokens, connection strings, tags, raw parameters, guest output and exception messages. Guest log locations are included for local troubleshooting. Reports contain operational inventory such as subscription and resource IDs, subnet and private IP. Plan exports are a separate format that includes the administrator username and, on Ubuntu, the public key needed to reuse the plan.

### Plans and guest logs

- To import a plan, first connect and select its subscription/tenant, then choose **Import plan**. The required catalogue must be loaded. Windows requires the administrator password again; Ubuntu restores the public key from the plan. Existing schema v1 plans import as Windows. Additional imported tags are preserved and shown in the review.
- Plan exports contain package IDs; the selected catalogue supplies their versions. Keep the associated Git commit with exported plans.
- The password remains a `SecureString` for Azure parameters and is not written to the plan, template, guest script or application log. Azure validates its complexity.
- Guest logs and full package-result JSON are saved in `C:\ProgramData\AzureServerBuilder\Logs` on Windows or `/var/log/azure-server-builder` on Ubuntu. Run Command returns a bounded summary; a missing or failed status is treated as a failure.
- If a package fails after VM creation, the VM and related resources remain for diagnosis. The app does not roll back or automatically delete partially created resources. It does not currently offer installation retry against an existing VM.
- Deleting the VM alone retains the OS disk, data disks and NIC because their delete options are `Detach`; account for retained resources and charges during cleanup.
- The desktop Activity view is in memory. Azure deployment history and guest files provide persistent records; central audit logging is not implemented.

## Validation

Run the offline checks in PowerShell 7 STA. Synthetic Linux execution tests additionally require **Git Bash and Python 3 on the development workstation**; they are not required to run the desktop application:

```powershell
pwsh -NoProfile -STA -File .\Tests\Test-All.ps1
```

If those tools are outside their normal locations, supply `-BashPath` and `-PythonPath`. To explicitly omit synthetic Linux execution when the tools are unavailable, use `-SkipLinuxRunner`; that omission is reported. `-SkipGui` omits the WPF smoke check.

Checks cover PowerShell syntax, installer source/hash/publisher validation, mocked setup and launcher behavior, Windows/Linux plan rules, SSH key validation, secret-free export, legacy migration, both ARM templates, OS-compatible dependency ordering, tampered scripts, safe guest-runner success/failure/reboot outcomes, mocked Azure validation/deployment guards, WPF rendering, image/authentication switching, role filtering, plan import, preview invalidation and the asynchronous GUI worker.

The Windows guest-runner tests use safe synthetic packages under PowerShell 7, and feature calls are mocked. The Ubuntu runner executes synthetic Bash packages through Git Bash, with root/cloud-init/system-path checks mocked only in the test harness; actual apt scripts are syntax-checked and never installed on the workstation. Native Ubuntu behavior and real Windows PowerShell 5.1 guest execution remain to be validated. One directory-junction test is explicitly skipped when the environment cannot create junctions. No Azure modules were installed and no subscription was accessed during development.

Setup tests mock downloads, signatures, elevation and MSI processes. They do not install or upgrade PowerShell on the development workstation; an end-to-end MSI installation remains to be tested on a disposable Windows machine.

Az prerequisite tests exercise both package managers, partial installs, retries, and `-WhatIf` with offline fixtures. A separate check downloaded the four Gallery modules to a temporary directory and imported them through the kit's Azure adapter.

## Current limits

This version builds new Windows and Ubuntu VMs. It does not include other Linux distributions, ARM64 images, Ubuntu Pro, SSH private-key generation/storage, domain join, Azure Compute Gallery images, availability zones, management of existing disks, custom per-application parameter forms, automatic Git synchronization, negotiated pricing, quota increase requests, central approval workflows, monitoring/backup policy configuration or automatic cleanup. Customize reviewed package scripts and role profiles for server-specific configuration. These are natural extension points rather than completed features.

## Microsoft references

- [SKU availability and restrictions](https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/error-sku-not-available)
- [ARM deployment What-If](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deploy-what-if)
- [Windows VM Run Command, permissions and limits](https://learn.microsoft.com/en-us/azure/virtual-machines/windows/run-command)
- [Linux VM Run Command, permissions and limits](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/run-command)
- [Canonical Ubuntu Azure image references](https://ubuntu.com/azure/docs/azure-how-to/instances/find-ubuntu-images/)
- [Azure SSH key support](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/ssh-from-windows)
- [Virtual machine ARM schema](https://learn.microsoft.com/en-us/azure/templates/microsoft.compute/2024-07-01/virtualmachines)
- [Azure PowerShell process-scoped configuration](https://learn.microsoft.com/en-us/powershell/azure/configure-global-settings)
