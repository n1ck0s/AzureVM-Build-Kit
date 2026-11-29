# Azure Server Builder

A working first-version PowerShell/WPF desktop application for defining a Windows Server VM, selecting a server function and approved application packages, reviewing Azure changes, and deploying the build.

**Status:** the desktop UI and offline tests have been exercised. Live authentication, Azure template validation, VM deployment and real Windows feature/MSI installation have **not** been tested against an Azure subscription. Start with an isolated development resource group.

## Start the offline demo

Requires Windows and PowerShell **7.2 or later**, launched in STA mode. Windows PowerShell 5.1 is not the desktop application's runtime.

Open PowerShell 7 in this folder:

```powershell
.\Start-Builder.cmd -Demo
```

Or:

```powershell
pwsh -NoProfile -STA -File .\Start-AzureServerBuilder.ps1 -Demo
```

The demo uses clearly marked sample inventory. Authentication, Azure preview and deployment are disabled. You can explore the GUI, choose a role and packages, and export a build plan. Demo subscription and subnet IDs are placeholders.

![Desktop preview](docs/preview.png)

## Connect to Azure

Install the four required Microsoft Az modules using the supplied script:

```powershell
.\Install-Prerequisites.ps1
.\Start-Builder.cmd
```

The installer uses PowerShell Gallery and CurrentUser scope. Follow your organization's module-signing and execution-policy requirements; the launcher does not change execution policy. The app does not install modules or authenticate on launch.

1. Select **Connect to Azure**. Interactive browser authentication supports your account's MFA requirements. For device authentication, tick **Device login** first and follow instructions in **Activity**.
2. Select a subscription, existing resource group, region, compatible VM size and existing subnet.
3. Enter the server name, local administrator, password, disk configuration and ownership tags.
4. In **Applications**, open a reviewed catalogue from your Git checkout, select a server function, and adjust the package checkboxes. Dependencies are added automatically and displayed in installation order in the build review.
5. In **Review**, refresh the plan and select **Validate + Azure preview**. This performs read checks, ARM validation and What-If without creating resources.
6. Review the changes, then select **Deploy reviewed build** and confirm the specific VM, resource group, region and subscription. This creates billable resources. Changes to the configuration invalidate the preview.
7. Keep the application open during deployment. **Activity** records progress and the final result. A required reboot is reported for you to schedule; package scripts must not initiate one.

The Azure identity needs sufficient permissions to read inventory, validate/preview deployments, create the VM/NIC/NSG/disk and managed identity, join the selected subnet, and execute VM Run Command. Resource-group Contributor plus suitable subnet permissions is a common starting point; your administrator should scope access according to policy. The app does not grant itself access or register providers automatically. Ensure Microsoft.Compute and Microsoft.Network are registered in the subscription.

## What the first version creates

| Setting | Behavior |
| --- | --- |
| Operating system | Microsoft Windows Server 2022 or 2025 Datacenter, x64 Generation 2 |
| Placement | Selected subscription, existing resource group and region; regional VM, no availability zone selection |
| VM sizes | Loaded from Azure; region restrictions, Generation 2, architecture and Trusted Launch compatibility are checked |
| Network | New private NIC on an existing same-region, same-subscription subnet; no public IP |
| Security | Trusted Launch, Secure Boot, vTPM, system-assigned managed identity, NIC NSG denying Internet inbound |
| Updates | Windows automatic OS patch mode; managed boot diagnostics |
| Storage | Standard SSD or compatible Premium SSD OS disk; existing data disks are not managed |
| Installation | Reviewed scripts sent through Azure Run Command; no inbound PowerShell or RDP needed for installation |
| Plans | Import/export JSON with approved configuration fields; no administrator password |

Your existing Bastion, VPN or private network provides administrative access. The application does not create an outbound path. Your subnet needs suitable NAT, firewall or other egress for the Azure VM agent/Run Command and any installer downloads. NSG defaults still permit VirtualNetwork traffic; adapt network policy to your organization's requirements.

VM, NIC, NSG and OS disk names must be unused. The app refuses detected collisions and What-If modifications/deletions. Incremental ARM deployment is used, with a fresh preflight immediately before creation. Concurrent changes by other tools can still race with validation.

The image version currently resolves to `latest`; an exported plan is a configuration recipe, not a fully immutable image/package lock. For identical rebuilds, retain the reviewed Git commit and extend the template to pin an exact image version.

## Git package repository

The `Catalog` directory can live in this repository or a separate Git repository. Use your normal authenticated Git client to clone/check out a reviewed commit. In the GUI, use **Open catalogue** to select its `catalog.json`, or start with:

```powershell
pwsh -STA -File .\Start-AzureServerBuilder.ps1 -CatalogPath C:\Repos\server-packages\catalog.json
```

The GUI reads a local Git checkout. It does not perform Git login, pull, push or approval operations. After updating the checkout, reopen the catalogue. Package scripts are SHA-256 checked when loaded and again before Azure resources are created. Hashes detect changes; they do not establish publisher trust. Keep catalogue changes under normal code review and repository access controls.

Bundled packages:

- **IIS Web Server:** installs IIS and management tools. Sites and certificates are separate configuration.
- **Windows File Server:** installs the File Server role. Shares, ACLs and data disks are separate configuration.
- **Windows Server Backup:** installs the feature. Backup destinations, policies and schedules are separate configuration.

Server functions include general purpose, web server, file server and custom. See [Catalog/README.md](Catalog/README.md) for adding internal applications, dependencies, role profiles and a pinned MSI installer. The MSI template is deliberately excluded from the active catalogue until configured and reviewed.

Packages execute as SYSTEM in the Windows guest and must be noninteractive, idempotent, compatible with Windows PowerShell 5.1, and must not reboot. Scripts and the catalogue must contain no passwords, SAS tokens, repository credentials or license secrets. For private binary storage, implement managed-identity retrieval with appropriate RBAC and network access; that integration is not included in this version.

## Plans, logs and recovery

- To import a plan, first connect and select its subscription/tenant, then choose **Import plan**. The required catalogue must be loaded. Enter the administrator password again. Additional imported tags are preserved and shown in the review.
- Plan exports contain package IDs; the selected catalogue supplies their versions. Keep the associated Git commit with exported plans.
- The password remains a `SecureString` for Azure parameters and is not written to the plan, template, guest script or application log. Azure validates its complexity.
- Guest transcripts and full package-result JSON are saved in `C:\ProgramData\AzureServerBuilder\Logs` on the VM. Run Command returns a bounded summary; a missing or failed status is treated as a failure.
- If a package fails after VM creation, the VM and related resources remain for diagnosis. The app does not roll back or automatically delete partially created resources. It does not currently offer installation retry against an existing VM.
- Deleting the VM alone retains the OS disk and NIC because their delete options are `Detach`; account for retained resources and charges during cleanup.
- The desktop Activity view is in memory. Azure deployment history and guest files provide persistent records; central audit logging is not implemented.

## Validation

Run the offline checks in PowerShell 7 STA:

```powershell
pwsh -NoProfile -STA -File .\Tests\Test-All.ps1
```

Checks cover PowerShell syntax, core plan rules, secret-free export, ARM structure, dependency ordering, tampered scripts, safe guest-runner success/failure/reboot outcomes, mocked Azure validation/deployment guards, WPF rendering, role selection, plan import, preview invalidation and the asynchronous GUI worker.

The guest-runner tests use safe synthetic packages under PowerShell 7, and feature calls are mocked. Real Windows PowerShell 5.1 guest execution remains to be validated; this development machine blocks temporary 5.1 script execution. One directory-junction test is explicitly skipped when the environment cannot create junctions. No Azure modules were installed and no subscription was accessed during development.

## Deliberate first-version limits

This version builds new Windows VMs only. It does not include Linux, domain join, Azure Compute Gallery images, availability zones, data disks, custom per-application parameter forms, automatic Git synchronization, cost estimates, quota guarantees, central approval workflows, monitoring/backup policy configuration or automatic cleanup. Customize reviewed package scripts and role profiles for server-specific configuration. These are natural extension points rather than completed features.

## Microsoft references

- [SKU availability and restrictions](https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/error-sku-not-available)
- [ARM deployment What-If](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deploy-what-if)
- [Windows VM Run Command, permissions and limits](https://learn.microsoft.com/en-us/azure/virtual-machines/windows/run-command)
- [Virtual machine ARM schema](https://learn.microsoft.com/en-us/azure/templates/microsoft.compute/2024-07-01/virtualmachines)
- [Azure PowerShell process-scoped configuration](https://learn.microsoft.com/en-us/powershell/azure/configure-global-settings)
