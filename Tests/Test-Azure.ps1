#requires -Version 7.0
# Offline contract tests: all Azure commands are mocked inside the adapter module.
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Azure.psm1') -Force -PassThru
$core = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Core.psm1') -Force -PassThru
$packages = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Packages.psm1') -Force -PassThru
$catalog = Import-PackageCatalog -CatalogPath (Join-Path $PSScriptRoot '../Catalog/catalog.json')
$script:Passed = 0
$testReportRoot = Join-Path ([IO.Path]::GetTempPath()) ('AzVmKit-Reports-' + [guid]::NewGuid().ToString('N'))
$PSDefaultParameterValues = $PSDefaultParameterValues.Clone()
$PSDefaultParameterValues['Invoke-BuilderDeployment:ReportDirectory'] = $testReportRoot
try {
function Assert-True([bool]$Condition, [string]$Description) {
    if (-not $Condition) { throw "FAIL: $Description" }
    $script:Passed++
}
function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Description) {
    try { & $Action | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw "FAIL: $Description. Unexpected error: $($_.Exception.Message)" }
        $script:Passed++; return
    }
    throw "FAIL: $Description. Expected an exception."
}

& $module {
    param($Core, $Packages)
    $script:RealCore = $Core
    $script:RealPackages = $Packages
    $script:State = @{}
    function script:Test-BuildPlan { param($Plan) & $script:RealCore.ExportedCommands['Test-BuildPlan'] -Plan $Plan }
    function script:Get-BuildOsType { param($Plan) & $script:RealCore.ExportedCommands['Get-BuildOsType'] -Plan $Plan }
    function script:Get-BuildImageReference { param($Plan) & $script:RealCore.ExportedCommands['Get-BuildImageReference'] -Plan $Plan }
    function script:New-BuildParameters { param($Plan, $AdminPassword) & $script:RealCore.ExportedCommands['New-BuildParameters'] -Plan $Plan -AdminPassword $AdminPassword }
    function script:Get-PackageOsType { param($Package) & $script:RealPackages.ExportedCommands['Get-PackageOsType'] -Package $Package }
    function script:Resolve-BuildPackages { param($Catalog, $PackageIds, $OsType) $script:State.PackageResolveOs = $OsType; & $script:RealPackages.ExportedCommands['Resolve-BuildPackages'] -Catalog $Catalog -PackageIds $PackageIds -OsType $OsType }
    function script:New-PackageInstallScript { param($Catalog, $PackageIds, $OsType) if ($script:State.PackageFailure) { throw 'Package hash mismatch' }; $script:State.PackageScriptOs = $OsType; & $script:RealPackages.ExportedCommands['New-PackageInstallScript'] -Catalog $Catalog -PackageIds $PackageIds -OsType $OsType }
    function script:Get-AzComputeResourceSku { [CmdletBinding()]param($Location, $DefaultProfile) $script:State.Reads++; $script:State.Skus }
    function script:Get-AzVMUsage {
        [CmdletBinding()]param($Location, $DefaultProfile)
        $script:State.Reads++
        $script:State.QuotaLocation = $Location
        $script:State.QuotaSubscription = $DefaultProfile.Subscription.Id
        if ($script:State.UsageDenied) { throw 'Access denied to regional usage' }
        $script:State.Usage
    }
    function script:Get-AzResourceGroup { [CmdletBinding()]param($Name, $DefaultProfile) $script:State.Reads++; [pscustomobject]@{ ResourceGroupName = $Name; Location = 'australiasoutheast' } }
    function script:Get-AzVirtualNetwork { [CmdletBinding()]param($Name, $ResourceGroupName, $DefaultProfile) $script:State.Reads++; $script:State.Network }
    function script:Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $DefaultProfile) $script:State.Reads++; $script:State.Resources }
    function script:Get-AzVMImage { [CmdletBinding()]param($Location,$PublisherName,$Offer,$Skus,$Version,$DefaultProfile) $script:State.Reads++; $script:State.ImageArguments = @{} + $PSBoundParameters; $script:State.Image }
    function script:Test-AzResourceGroupDeployment { [CmdletBinding()]param($ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile) $script:State.Reads++; $script:State.ValidationArguments = @{} + $PSBoundParameters; $script:State.Validation }
    function script:Get-AzResourceGroupDeploymentWhatIfResult { [CmdletBinding()]param($ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile,$ResultFormat) $script:State.Reads++; $script:State.WhatIfArguments = @{} + $PSBoundParameters; [pscustomobject]@{ Changes = $script:State.Changes; Error = $null } }
    function script:New-AzResourceGroupDeployment {
        [CmdletBinding()]param($Name,$ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile)
        $script:State.Writes++; $script:State.DeploymentArguments = @{} + $PSBoundParameters
        if ($script:State.ArmFailure) { throw 'Simulated ARM failure: token=REPORT-CANARY-ARM' }
        [pscustomobject]@{ ProvisioningState = 'Succeeded'; Outputs=@{
            subnetId=@{Value=$TemplateParameterObject.subnetId}; privateIpAddress=@{Value='10.10.2.7'}
            unrelated=@{Value='Bearer REPORT-CANARY-OUTPUT'}
        } }
    }
    function script:Invoke-AzRestMethod {
        [CmdletBinding()]param($Method,$Path,$DefaultProfile)
        $items = @(
            @{properties=@{provisioningOperation='Create';provisioningState='Succeeded';targetResource=@{id=$script:State.Changes[1].ResourceId}}}
            @{properties=@{provisioningOperation='Read';provisioningState='Succeeded';targetResource=@{id=$script:State.Changes[0].ResourceId}}}
        )
        @{StatusCode=200;Content=(@{value=$items} | ConvertTo-Json -Depth 6)}
    }
    function script:Get-AzVM {
        [CmdletBinding()]param($ResourceGroupName,$Name,[switch]$Status,$DefaultProfile)
        $script:State.Reads++
        if ($Status) { return [pscustomobject]@{ VMAgent=@{Statuses=@(@{Code='ProvisioningState/succeeded'})} } }
        @{ Id=$script:State.Changes[0].ResourceId; Location='australiaeast'; HardwareProfile=@{VmSize='Standard_D2s_v5'}
           StorageProfile=@{DataDisks=$script:State.Disks; ImageReference=@{ExactVersion='2026.12.01'}; OsDisk=@{DiskSizeGB=128; ManagedDisk=@{StorageAccountType='Premium_LRS'}}}
           OsProfile=@{AdminUsername='REPORT-CANARY-ADMIN';SshPublicKeys='REPORT-CANARY-SSH'} }
    }
    function script:Invoke-AzVMRunCommand { [CmdletBinding()]param($ResourceGroupName,$VMName,$CommandId,$ScriptString,$DefaultProfile) $script:State.Writes++; $script:State.CommandId = $CommandId
        if ($ScriptString.Contains('ASB_DISKS_OK')) {
            $script:State.Calls += $CommandId
            return @{ Value=@(@{Message=$script:State.DiskOutput}) }
        }
        $script:State.Calls += 'Packages'
        [pscustomobject]@{ Value = @([pscustomobject]@{ Message = $script:State.RunOutput }) } }
} $core $packages

$subscription = '11111111-1111-1111-1111-111111111111'
$tenant = '22222222-2222-2222-2222-222222222222'
$subnetId = "/subscriptions/$subscription/resourceGroups/network-rg/providers/Microsoft.Network/virtualNetworks/private-vnet/subnets/servers"
$plan = @{
    SchemaVersion = 1; AdminUsername = 'asboperator'; RoleId = 'web'; Tags = @{ Environment = 'Development'; Owner = 'Offline test' }; CreatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    SubscriptionId = $subscription; TenantId = $tenant; ResourceGroupName = 'server-rg'; VmName = 'APP01'
    Location = 'australiaeast'; VmSize = 'Standard_D2s_v5'; SubnetId = $subnetId
    OsDiskType = 'Premium_LRS'; OsDiskSizeGB = 127; ImageSku = '2022-datacenter-g2'; PackageIds = @('iis')
}
$context = [pscustomobject]@{ Subscription = @{ Id = $subscription }; Tenant = @{ Id = $tenant } }
$password = ConvertTo-SecureString 'OfflineTestOnly!9287' -AsPlainText -Force

function Reset-Fixtures {
    & $module {
        param($Id)
        $caps = @(
            @{ Name = 'HyperVGenerations'; Value = 'V1,V2' }, @{ Name = 'CpuArchitectureType'; Value = 'x64' },
            @{ Name = 'MaxDataDiskCount'; Value = '2' },
            @{ Name = 'PremiumIO'; Value = 'True' }, @{ Name = 'vCPUs'; Value = '2' }, @{ Name = 'MemoryGB'; Value = '8' }
        )
        $script:State = @{
            Disks = @(); Calls = @(); DiskOutput = "ASB_DISK_READY:1`nASB_DISKS_OK"
            Reads = 0; Writes = 0; PackageFailure = $false; ArmFailure = $false; UsageDenied = $false; Resources = @(); Validation = @()
            Image = [pscustomobject]@{ HyperVGeneration = 'V2'; Architecture = 'x64'; OSDiskImage = @{ SizeInGb = 127 } }
            Skus = @([pscustomobject]@{ Name = 'Standard_D2s_v5'; Family = 'standardDSv5Family'; ResourceType = 'virtualMachines'; Locations = @('australiaeast'); Capabilities = $caps; Restrictions = @() })
            Usage = @(
                @{ Name=@{ Value='cores' }; CurrentValue=8; Limit=10 }
                @{ Name=@{ Value='standardDSv5Family' }; CurrentValue=0; Limit=2 }
            )
            Network = [pscustomobject]@{ Name = 'private-vnet'; ResourceGroupName = 'network-rg'; Location = 'australiaeast'; Subnets = @([pscustomobject]@{ Name = 'servers'; Id = $Id; Delegations = @() }) }
            Changes = @(
                [pscustomobject]@{ ChangeType = 'Create'; ResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/server-rg/providers/Microsoft.Compute/virtualMachines/APP01' }
                [pscustomobject]@{ ChangeType = 'Create'; ResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/server-rg/providers/Microsoft.Network/networkInterfaces/APP01-nic' }
                [pscustomobject]@{ ChangeType = 'Create'; ResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/server-rg/providers/Microsoft.Network/networkSecurityGroups/APP01-nsg' }
            )
            RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":true,"rebootRequired":true,"packages":[{"id":"iis","status":"succeeded","message":"ok"}]}'))
        }
    } $subnetId
}

Reset-Fixtures
$skus = @(Get-BuilderSkus -Location australiaeast -Context $context)
Assert-True ($skus.Count -eq 1 -and $skus[0].Cores -eq 2 -and $skus[0].MemoryGB -eq 8 -and $skus[0].PremiumIO) 'Compatible SKU exposes capacity and premium disk support'
& $module { $script:State.Skus[0].Restrictions = @(@{ Type = 'Location'; Values = @('australiaeast') }) }
Assert-True (@(Get-BuilderSkus -Location australiaeast -Context $context).Count -eq 0) 'Location-restricted SKU is excluded'
& $module { $script:State.Skus[0].Restrictions = @(@{ Type = 'Location'; Values = @('westus') }) }
Assert-True (@(Get-BuilderSkus -Location australiaeast -Context $context).Count -eq 1) 'Restriction for a different location does not block this region'
& $module { $script:State.Skus[0].Restrictions = @(@{ Type = 'Zone'; Values = @('australiaeast'); RestrictionInfo = @{ Zones = @('1') } }) }
Assert-True (@(Get-BuilderSkus -Location australiaeast -Context $context).Count -eq 1) 'Zone restriction does not block a regional VM'
& $module { $script:State.Skus[0].Capabilities += @{ Name = 'TrustedLaunchDisabled'; Value = 'True' } }
Assert-True (@(Get-BuilderSkus -Location australiaeast -Context $context).Count -eq 0) 'Trusted Launch incompatible SKU is excluded'
Reset-Fixtures
& $module { ($script:State.Skus[0].Capabilities | Where-Object Name -eq CpuArchitectureType).Value = 'Arm64' }
Assert-True (@(Get-BuilderSkus -Location australiaeast -Context $context).Count -eq 0) 'ARM64 SKU is excluded for Windows x64 image'

Reset-Fixtures
$preview = Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context
Assert-True ($preview.Valid -and $preview.Summary -match 'Create') 'Preview validates and returns resource changes'
Assert-True ($preview.Quota.Status -eq 'Sufficient' -and $preview.Quota.Summary -match '2 remaining') 'Exactly meeting regional and family quota is sufficient'
Assert-True ((& $module { $script:State.QuotaLocation }) -eq $plan.Location -and (& $module { $script:State.QuotaSubscription }) -eq $subscription) 'Usage lookup is scoped to the selected subscription and region'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Preview makes no resource writes'
$windowsPreviewArguments = & $module { $script:State.ValidationArguments }
Assert-True ($windowsPreviewArguments.TemplateFile -match 'windows-vm\.json$' -and $windowsPreviewArguments.TemplateParameterObject.adminPassword -is [securestring]) 'Legacy Windows preview retains its template and SecureString password'
$windowsImageArguments = & $module { $script:State.ImageArguments }
Assert-True ($windowsImageArguments.PublisherName -eq 'MicrosoftWindowsServer' -and $windowsImageArguments.Offer -eq 'WindowsServer' -and $windowsImageArguments.Skus -eq '2022-datacenter-g2') 'Windows image lookup is unchanged'
$wrong = [pscustomobject]@{ Subscription = @{ Id = [guid]::NewGuid() }; Tenant = @{ Id = $tenant } }
& $module { $script:State.Usage[1].Limit = 0 }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'Insufficient vCPU quota' 'Deployment rechecks family quota after an otherwise passing preview'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'A quota shortfall blocks all writes'
& $module { $script:State.Usage = @(@{ Name=@{ Value='cores' }; CurrentValue=10; Limit=10 }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'Insufficient vCPU quota' 'A confirmed regional shortfall wins even when the family quota is missing'
& $module { $script:State.Usage[0].CurrentValue = 0 }
Assert-True ((Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context).Quota.Status -eq 'Unknown') 'A missing family cannot be reported as sufficient'
Reset-Fixtures
& $module { $script:State.Usage[0].Remove('Limit') }
Assert-True ((Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context).Quota.Status -eq 'Unknown') 'A missing numeric limit is unknown, not zero'
& $module { $script:State.UsageDenied = $true }
$unknownPreview = Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context
Assert-True ($unknownPreview.Valid -and $unknownPreview.Quota.Summary -match 'unavailable') 'Usage permission failure is explicit and still runs ARM validation'
Reset-Fixtures
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $wrong } 'does not match' 'Mismatched Azure subscription is rejected'
& $module { $script:State.Network.Location = 'westus' }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'same Azure region' 'Cross-region subnet is rejected'
Reset-Fixtures
& $module { $script:State.Resources = @(@{ ResourceType = 'Microsoft.Compute/virtualMachines'; Name = 'APP01' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'already exists' 'Existing VM is never redeployed'
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'already exists' 'An existing VM also blocks the deploy action'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Resource collision cannot invoke deployment or application installation'
Reset-Fixtures
& $module { $script:State.Resources = @(@{ ResourceType = 'Microsoft.Compute/disks'; Name = 'APP01-osdisk' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'already exists' 'Existing disk name is rejected'
Reset-Fixtures
& $module { $script:State.Network.Subnets[0].Delegations = @(@{ ServiceName = 'Microsoft.Web/serverFarms' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'delegated' 'Delegated subnet is rejected'
Reset-Fixtures
& $module { ($script:State.Skus[0].Capabilities | Where-Object Name -eq PremiumIO).Value = 'False' }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'Premium SSD' 'Incompatible premium storage is rejected'
Reset-Fixtures
& $module { $script:State.Validation = @(@{ Message = 'Denied by Azure Policy' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'Denied by Azure Policy' 'ARM validation error stops preview'
Reset-Fixtures
& $module { $script:State.Changes = @(@{ ChangeType = 'Modify'; ResourceId = '/existing/vm' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'existing resources' 'What-if modification of existing resource is rejected'
Reset-Fixtures
& $module { $script:State.Changes = @() }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'did not confirm' 'An incomplete what-if response is rejected'

Reset-Fixtures
$reportCount = @(Get-ChildItem -LiteralPath $testReportRoot -Directory -ErrorAction SilentlyContinue).Count
Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -WhatIf
Assert-True (@(Get-ChildItem -LiteralPath $testReportRoot -Directory -ErrorAction SilentlyContinue).Count -eq $reportCount) 'WhatIf does not publish a deployment report'
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'WhatIf makes no Azure calls'
& $module { $script:State.PackageFailure = $true }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'hash mismatch' 'Package tampering stops deployment before writes'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Package failure leaves Azure untouched'
Reset-Fixtures
$snapshot = @{ CheckedUtc=[datetimeoffset]::UtcNow; ApprovedUtc=[datetimeoffset]::UtcNow; Cost=@{Currency='USD'; Hours=730; TotalMonthly=103.25; Summary='REPORT-CANARY-COST'}
    Quota=@{Status='Unknown'; RequiredCores=2; RegionalUsed=8; RegionalLimit=10; Summary='REPORT-CANARY-QUOTA'} }
$result = Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -ReviewSnapshot $snapshot -Confirm:$false
$jsonPath = Join-Path (Split-Path $result.ReportPath) 'build.json'
$built = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json
Assert-True ((Test-Path -LiteralPath $result.ReportPath) -and $built.Outcome -eq 'Succeeded' -and $built.DeploymentId.EndsWith($result.DeploymentName)) 'A successful deployment publishes a matched HTML/JSON pair with its ARM ID'
Assert-True ($built.Infrastructure.PrivateIp -eq '10.10.2.7' -and $built.Infrastructure.SubnetId -eq $subnetId -and $built.Infrastructure.ImageVersion -eq '2026.12.01' -and $built.Infrastructure.DiskGiB -eq 128 -and $built.Target.DiskGiB -eq 127) 'Azure observations and requested settings stay distinct'
$html = [IO.File]::ReadAllText($result.ReportPath)
Assert-True ($html.Contains($built.BuildId) -and $html.Contains('10.10.2.7') -and $html.Contains('103.25') -and $html.Contains('2026.12.01')) 'HTML includes the same build, observations and approved estimate as JSON'
Assert-True ($built.ApprovedReview.TotalMonthly -eq 103.25 -and $built.ApprovedReview.RegionalUsed -eq 8 -and $null -eq $built.ApprovedReview.FamilyLimit -and $built.ApprovedReview.ApprovedUtc) 'The approved cost and quota snapshot preserves numeric values, time and unknowns'
Assert-True ($result.ProvisioningState -eq 'Succeeded' -and $result.RebootRequired) 'Successful guest result is returned with reboot requirement'
Assert-True ((& $module { $script:State.Writes }) -eq 2) 'Deployment and guest command each execute once'
Assert-True ((& $module { $script:State.CommandId }) -eq 'RunPowerShellScript') 'Windows applications still use PowerShell guest execution'
Reset-Fixtures
& $module { $script:State.RunOutput = 'Execution completed without a structured package result.' }
$saved = @{}
$onSaved = { param($Path); $saved.Path = $Path }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false -OnReportSaved $onSaved } 'could not be verified' 'Missing guest marker is not reported as success'
$partial = Get-Content -LiteralPath (Join-Path (Split-Path $saved.Path) 'build.json') -Raw | ConvertFrom-Json
Assert-True ($partial.Outcome -eq 'Partially completed' -and $partial.Infrastructure.VmState -eq 'Created' -and $partial.Packages[0].Status -eq 'Unverified' -and $null -eq $partial.RebootRequired) 'Unconfirmed guest result cannot claim installation or reboot status'
Reset-Fixtures
& $module { $script:State.ArmFailure = $true }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false -OnReportSaved $onSaved } 'Simulated ARM failure' 'ARM failure is preserved alongside the saved report'
$partial = Get-Content -LiteralPath (Join-Path (Split-Path $saved.Path) 'build.json') -Raw | ConvertFrom-Json
Assert-True ($partial.Outcome -eq 'Partially completed' -and $partial.Infrastructure.VmState -eq 'Unverified' -and $partial.ConfirmedResources.Count -eq 1 -and $partial.ConfirmedResources[0] -match 'networkInterfaces') 'Partial ARM operations identify only verified resources'
Reset-Fixtures
& $module { $script:State.RunOutput += "`n" + $script:State.RunOutput }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'ambiguous' 'Multiple guest markers are rejected'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:bm90LWpzb24=' }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'result is invalid' 'Malformed guest JSON is rejected'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":false,"rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'packages failed' 'Guest failure overrides a successful Azure command status'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":"true","rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'packages failed' 'Guest success must be a Boolean'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":true,"rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -Confirm:$false } 'incomplete' 'Missing package results cannot claim success'

# Ubuntu uses the same orchestration with an SSH-only template and shell packages.
$linuxPlan = $plan.Clone()
$linuxPlan.SchemaVersion = 2
$linuxPlan.OsType = 'Linux'
$linuxPlan.ImageOffer = 'ubuntu-24_04-lts'
$linuxPlan.ImageSku = 'server'
$linuxPlan.OsDiskSizeGB = 32
$linuxPlan.SshPublicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea offline-public-test-key'
$linuxPlan.RoleId = 'ubuntu-web'
$linuxPlan.PackageIds = @('nginx')
function Reset-LinuxFixtures {
    Reset-Fixtures
    & $module {
        $script:State.Image.OSDiskImage.SizeInGb = 30
        $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":true,"rebootRequired":false,"packages":[{"id":"ubuntu-base-tools","status":"succeeded","message":"ok"},{"id":"nginx","status":"succeeded","message":"ok"}]}'))
    }
}

Reset-Fixtures
Assert-Throws { Test-BuilderDeployment -Plan $plan -Context $context } 'Windows administrator password' 'Windows still requires a password when the adapter parameter is optional'
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'Missing Windows credentials are rejected before Azure calls'
Reset-LinuxFixtures
$linuxPreview = Test-BuilderDeployment -Plan $linuxPlan -Context $context
Assert-True $linuxPreview.Valid 'Ubuntu preview works without an administrator password'
$linuxPreviewArguments = & $module { $script:State.ValidationArguments }
Assert-True ($linuxPreviewArguments.TemplateFile -match 'linux-vm\.json$' -and -not $linuxPreviewArguments.TemplateParameterObject.ContainsKey('adminPassword')) 'Ubuntu preview uses Linux template without password parameter'
Assert-True ($linuxPreviewArguments.TemplateParameterObject.sshPublicKey -eq $linuxPlan.SshPublicKey -and $linuxPreviewArguments.TemplateParameterObject.imageOffer -eq 'ubuntu-24_04-lts') 'Ubuntu template receives the selected image offer and public key'
$linuxImageArguments = & $module { $script:State.ImageArguments }
Assert-True ($linuxImageArguments.PublisherName -eq 'Canonical' -and $linuxImageArguments.Offer -eq 'ubuntu-24_04-lts' -and $linuxImageArguments.Skus -eq 'server' -and $linuxImageArguments.Version -eq 'latest') 'Ubuntu lookup uses the Canonical x64 server reference'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Ubuntu preview makes no writes'
Reset-LinuxFixtures
$linux26Plan = $linuxPlan.Clone(); $linux26Plan.ImageOffer = 'ubuntu-26_04-lts'
$null = Test-BuilderDeployment -Plan $linux26Plan -AdminPassword $null -Context $context
Assert-True ((& $module { $script:State.ImageArguments.Offer }) -eq 'ubuntu-26_04-lts') 'Ubuntu 26.04 selection is preserved in live image lookup'
Reset-LinuxFixtures
$linuxResult = Invoke-BuilderDeployment -Plan $linuxPlan -Context $context -Catalog $catalog -Confirm:$false
Assert-True ($linuxResult.ProvisioningState -eq 'Succeeded' -and -not $linuxResult.RebootRequired) 'Ubuntu deployment returns verified package outcome without a password'
$linuxDeploymentArguments = & $module { $script:State.DeploymentArguments }
Assert-True ($linuxDeploymentArguments.TemplateFile -match 'linux-vm\.json$' -and -not $linuxDeploymentArguments.TemplateParameterObject.ContainsKey('adminPassword')) 'Ubuntu deployment uses SSH-only parameters'
Assert-True ((& $module { $script:State.CommandId }) -eq 'RunShellScript') 'Ubuntu application installation uses RunShellScript'
Assert-True ((& $module { $script:State.PackageResolveOs -eq 'Linux' -and $script:State.PackageScriptOs -eq 'Linux' })) 'Linux package compatibility and script generation are selected explicitly'
Assert-True ((& $module { $script:State.Writes }) -eq 2) 'Ubuntu creates resources once and invokes packages once'
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":false,"rebootRequired":false,"packages":[{"id":"ubuntu-base-tools","status":"failed","exitCode":23,"message":"-----BEGIN PRIVATE KEY----- REPORT-CANARY-GUEST"},{"id":"nginx","status":"skipped","token":"REPORT-CANARY-TOKEN"}]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $linuxPlan -Context $context -Catalog $catalog -Confirm:$false -OnReportSaved $onSaved } 'packages failed' 'Verified guest failure still propagates to the GUI'
$partial = Get-Content -LiteralPath (Join-Path (Split-Path $saved.Path) 'build.json') -Raw | ConvertFrom-Json
Assert-True ($partial.Outcome -eq 'Partially completed' -and ($partial.Packages.Status -join ',') -eq 'failed,skipped' -and $partial.Packages[0].ExitCode -eq 23 -and $partial.GuestLogDirectory -eq '/var/log/azure-server-builder') 'Partial build preserves package order, exit code and diagnostic location'
Reset-LinuxFixtures
Invoke-BuilderDeployment -Plan $linuxPlan -Context $context -Catalog $catalog -WhatIf
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'Ubuntu WhatIf makes no Azure calls'
Reset-LinuxFixtures
$wrongPackagesPlan = $linuxPlan.Clone(); $wrongPackagesPlan.PackageIds = @('iis')
Assert-Throws { Invoke-BuilderDeployment -Plan $wrongPackagesPlan -Context $context -Catalog $catalog -Confirm:$false } 'Windows|Linux|operating system|compatible' 'Windows packages cannot be installed on Ubuntu'
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'Incompatible packages are rejected before any Azure calls'
Reset-LinuxFixtures
$wrongRolePlan = $linuxPlan.Clone(); $wrongRolePlan.RoleId = 'web'
Assert-Throws { Invoke-BuilderDeployment -Plan $wrongRolePlan -Context $context -Catalog $catalog -Confirm:$false } 'role is incompatible' 'Windows roles cannot be used for an Ubuntu plan'
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'Incompatible role is rejected before any Azure calls'
Reset-LinuxFixtures
& $module { $script:State.Image.HyperVGeneration = 'V1' }
Assert-Throws { Test-BuilderDeployment -Plan $linuxPlan -Context $context } 'Generation 2' 'Ubuntu image must be Generation 2'
Reset-LinuxFixtures
& $module { $script:State.Image.Architecture = 'Arm64' }
Assert-Throws { Test-BuilderDeployment -Plan $linuxPlan -Context $context } 'x64 architecture' 'Ubuntu image must match the x64 VM sizes'
Reset-LinuxFixtures
& $module { $script:State.Image.OSDiskImage.SizeInGb = 64 }
Assert-Throws { Test-BuilderDeployment -Plan $linuxPlan -Context $context } 'at least 64 GB' 'Azure image disk minimum is enforced for Ubuntu'
Reset-LinuxFixtures
& $module { $script:State.RunOutput = 'Guest completed but no machine-readable result was returned.' }
Assert-Throws { Invoke-BuilderDeployment -Plan $linuxPlan -Context $context -Catalog $catalog -Confirm:$false } '/var/log/azure-server-builder' 'Unverified Ubuntu results point to Linux guest logs'
Reset-LinuxFixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":false,"rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $linuxPlan -Context $context -Catalog $catalog -Confirm:$false } 'packages failed.+/var/log/azure-server-builder' 'Failed Ubuntu packages cannot be reported as success'

foreach ($os in 'Windows','Linux') {
    $argsForBuild = @{ Context=$context; Catalog=$catalog; Confirm=$false }
    if ($os -eq 'Windows') {
        Reset-Fixtures
        $recipe = $plan.Clone()
        $recipe.OsType='Windows'; $recipe.ImageOffer='WindowsServer'; $recipe.SshPublicKey=''
        $argsForBuild.AdminPassword = $password
        $target = 'E'; $command = 'RunPowerShellScript'
    } else {
        Reset-LinuxFixtures
        $recipe = $linuxPlan.Clone()
        $target = '/data/files'; $command = 'RunShellScript'
    }
    $recipe.SchemaVersion=3
    $recipe.DataDisks=@(@{SizeGiB=32;Type='StandardSSD_LRS';Target=''},@{SizeGiB=128;Type='Premium_LRS';Target=$target})
    $argsForBuild.Plan=$recipe
    & $module {
        $script:State.Disks = @(@{Lun=1; DiskSizeGB=128; CreateOption='Empty'; ManagedDisk=@{
            Id=($script:State.Changes[0].ResourceId -replace 'virtualMachines/APP01','disks/APP01-data-1'); StorageAccountType='Premium_LRS'
        }})
    }
    $resultWithDisks = Invoke-BuilderDeployment @argsForBuild
    $diskReport = Get-Content (Join-Path (Split-Path $resultWithDisks.ReportPath) 'build.json') -Raw | ConvertFrom-Json
    Assert-True ((& $module { $script:State.Calls -join ',' }) -eq "$command,Packages" -and $diskReport.DataDisks[0].Status -eq 'Attached' -and $diskReport.DataDisks[1].Status -eq 'Ready') "$os prepares volumes before packages and preserves attach-only disks"
    & $module { $script:State.Calls=@(); $script:State.DiskOutput='ASB_DISKS_OK' }
    Assert-Throws { Invoke-BuilderDeployment @argsForBuild } 'disk setup could not be verified' 'Missing per-disk marker blocks applications'
    Assert-True ((& $module { $script:State.Calls -join ',' }) -eq $command) 'No applications after unverified disk setup'
    & $module { $script:State.Disks[0].ManagedDisk.Id='other'; $script:State.Calls=@() }
    Assert-Throws { Invoke-BuilderDeployment @argsForBuild } 'verify new data disk' 'Reject mismatched disk identity'
    Assert-True ((& $module { $script:State.Calls.Count }) -eq 0) 'No guest command on identity mismatch'
    & $module { $script:State.Resources=@(@{ResourceType='Microsoft.Compute/disks';Name='APP01-data-1'}) }
    Assert-Throws { Invoke-BuilderDeployment @argsForBuild } 'already exists' 'Reject disk name collision'
    & $module { $script:State.Resources=@(); ($script:State.Skus[0].Capabilities | Where-Object Name -eq MaxDataDiskCount).Value='1' }
    Assert-Throws { Invoke-BuilderDeployment @argsForBuild } 'allows 1 data disks' 'Enforce SKU limit'
}
Reset-Fixtures
# Authentication options are checked without loading Az or contacting Microsoft.
& $module {
    $script:State.InitializeCalls = 0
    function script:Initialize-BuilderAzure { $script:State.InitializeCalls++ }
    function script:Update-AzConfig {
        [CmdletBinding(SupportsShouldProcess)]
        param($LoginExperienceV2, $EnableLoginByWam, $EnableErrorRecordsPersistence, $Scope)
        $script:State.LoginConfig = @{} + $PSBoundParameters
        'configuration output must not leak into GUI subscription list'
    }
    function script:Connect-AzAccount {
        [CmdletBinding()]
        param($Scope, [switch]$SkipContextPopulation, [switch]$UseDeviceAuthentication)
        $script:State.LoginArguments = @{} + $PSBoundParameters
        'account output must not leak into GUI subscription list'
    }
    function script:Get-AzSubscription {
        [CmdletBinding()]param()
        [pscustomobject]@{ Id = '11111111-1111-1111-1111-111111111111'; TenantId = '22222222-2222-2222-2222-222222222222'; Name = 'Sandbox'; State = 'Enabled' }
        [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; TenantId = '22222222-2222-2222-2222-222222222222'; Name = 'Disabled'; State = 'Disabled' }
    }
    function script:Set-AzContext {
        [CmdletBinding()]param($SubscriptionId, $TenantId, $Scope)
        $script:State.ContextArguments = @{} + $PSBoundParameters
        [pscustomobject]@{ Subscription = @{ Id = $SubscriptionId }; Tenant = @{ Id = $TenantId } }
    }
}
$subscriptions = @(Connect-BuilderAzure -UseDeviceAuthentication)
Assert-True ($subscriptions.Count -eq 1 -and $subscriptions[0].Name -eq 'Sandbox') 'Login returns only enabled subscription rows'
$loginConfig = & $module { $script:State.LoginConfig }
Assert-True ($loginConfig.Scope -eq 'Process' -and $loginConfig.LoginExperienceV2 -eq 'Off' -and -not $loginConfig.EnableLoginByWam) 'Background login uses process-only configuration without console selection or WAM parent window'
$loginArguments = & $module { $script:State.LoginArguments }
Assert-True ($loginArguments.SkipContextPopulation -and $loginArguments.UseDeviceAuthentication -and $loginArguments.Scope -eq 'Process') 'Device login avoids automatic context population and user-persistent changes'
$selectedContext = Get-BuilderContext -SubscriptionId $subscription -TenantId $tenant
Assert-True ($selectedContext.Subscription.Id -eq $subscription -and $selectedContext.Tenant.Id -eq $tenant) 'Context selection uses the chosen subscription and tenant'
Assert-True ((& $module { $script:State.InitializeCalls }) -eq 2) 'Each fresh worker context initializes Azure modules'

$reports = @(Get-ChildItem -LiteralPath $testReportRoot -File -Recurse)
Assert-True ($reports.Count -gt 0 -and @($reports | Where-Object Name -eq 'build.json').Count * 2 -eq $reports.Count) 'Every deployment attempt publishes both formats'
foreach ($file in $reports) {
    $body = [IO.File]::ReadAllText($file.FullName)
    Assert-True ($body -notmatch 'REPORT-CANARY|asboperator|OfflineTestOnly|ssh-ed25519|AAAAC3Nza|PRIVATE KEY|adminUsername|adminPassword|SshPublicKey|AccessToken|ConnectionString') "Sensitive data is absent from $($file.Name)"
}
Reset-Fixtures
# A file cannot be used as a directory; exercise report I/O failure without changing ACLs.
$unwritable = $reports[0].FullName
$withoutReport = Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -ReportDirectory $unwritable -Confirm:$false 3>$null
Assert-True ($withoutReport.ProvisioningState -eq 'Succeeded' -and $null -eq $withoutReport.ReportPath) 'Report I/O failure preserves successful deployment status'
& $module { $script:State.PackageFailure = $true }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog $catalog -ReportDirectory $unwritable -Confirm:$false 3>$null } 'Package hash mismatch' 'Report I/O failure also preserves the underlying build failure'
Write-Output "PASS: $script:Passed Azure adapter and reporting checks (offline mocks; no Azure authentication or resources)."
} finally {
    $resolved = [IO.Path]::GetFullPath($testReportRoot)
    if ([IO.Path]::GetDirectoryName($resolved) -ieq [IO.Path]::GetTempPath().TrimEnd('\','/') -and [IO.Path]::GetFileName($resolved) -match '^AzVmKit-Reports-[0-9a-f]{32}$' -and [IO.Directory]::Exists($resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Remove-Module $module.Name -Force
}
