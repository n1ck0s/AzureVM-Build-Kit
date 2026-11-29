#requires -Version 7.0
# Offline contract tests: all Azure commands are mocked inside the adapter module.
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Azure.psm1') -Force -PassThru
$core = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Core.psm1') -Force -PassThru
$script:Passed = 0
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
    param($Core)
    $script:RealCore = $Core
    $script:State = @{}
    function script:Test-BuildPlan { param($Plan) & $script:RealCore.ExportedCommands['Test-BuildPlan'] -Plan $Plan }
    function script:New-BuildParameters { param($Plan, $AdminPassword) & $script:RealCore.ExportedCommands['New-BuildParameters'] -Plan $Plan -AdminPassword $AdminPassword }
    function script:Resolve-BuildPackages { param($Catalog, $PackageIds) $PackageIds | ForEach-Object { [pscustomobject]@{ Id = $_ } } }
    function script:New-PackageInstallScript { param($Catalog, $PackageIds) if ($script:State.PackageFailure) { throw 'Package hash mismatch' }; '# offline guest script' }
    function script:Get-AzComputeResourceSku { [CmdletBinding()]param($Location, $DefaultProfile) $script:State.Reads++; $script:State.Skus }
    function script:Get-AzResourceGroup { [CmdletBinding()]param($Name, $DefaultProfile) $script:State.Reads++; [pscustomobject]@{ ResourceGroupName = $Name; Location = 'australiasoutheast' } }
    function script:Get-AzVirtualNetwork { [CmdletBinding()]param($Name, $ResourceGroupName, $DefaultProfile) $script:State.Reads++; $script:State.Network }
    function script:Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $DefaultProfile) $script:State.Reads++; $script:State.Resources }
    function script:Get-AzVMImage { [CmdletBinding()]param($Location,$PublisherName,$Offer,$Skus,$Version,$DefaultProfile) $script:State.Reads++; [pscustomobject]@{ HyperVGeneration = 'V2'; OSDiskImage = @{ SizeInGb = 127 } } }
    function script:Test-AzResourceGroupDeployment { [CmdletBinding()]param($ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile) $script:State.Reads++; $script:State.Validation }
    function script:Get-AzResourceGroupDeploymentWhatIfResult { [CmdletBinding()]param($ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile,$ResultFormat) $script:State.Reads++; [pscustomobject]@{ Changes = $script:State.Changes; Error = $null } }
    function script:New-AzResourceGroupDeployment { [CmdletBinding()]param($Name,$ResourceGroupName,$TemplateFile,$TemplateParameterObject,$Mode,$DefaultProfile) $script:State.Writes++; [pscustomobject]@{ ProvisioningState = 'Succeeded' } }
    function script:Get-AzVM { [CmdletBinding()]param($ResourceGroupName,$Name,[switch]$Status,$DefaultProfile) $script:State.Reads++; [pscustomobject]@{ VMAgent = @{ Statuses = @(@{ Code = 'ProvisioningState/succeeded' }) } } }
    function script:Invoke-AzVMRunCommand { [CmdletBinding()]param($ResourceGroupName,$VMName,$CommandId,$ScriptString,$DefaultProfile) $script:State.Writes++; [pscustomobject]@{ Value = @([pscustomobject]@{ Message = $script:State.RunOutput }) } }
} $core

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
            @{ Name = 'PremiumIO'; Value = 'True' }, @{ Name = 'vCPUs'; Value = '2' }, @{ Name = 'MemoryGB'; Value = '8' }
        )
        $script:State = @{
            Reads = 0; Writes = 0; PackageFailure = $false; Resources = @(); Validation = @()
            Skus = @([pscustomobject]@{ Name = 'Standard_D2s_v5'; ResourceType = 'virtualMachines'; Locations = @('australiaeast'); Capabilities = $caps; Restrictions = @() })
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
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Preview makes no resource writes'
$wrong = [pscustomobject]@{ Subscription = @{ Id = [guid]::NewGuid() }; Tenant = @{ Id = $tenant } }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $wrong } 'does not match' 'Mismatched Azure subscription is rejected'
& $module { $script:State.Network.Location = 'westus' }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'same Azure region' 'Cross-region subnet is rejected'
Reset-Fixtures
& $module { $script:State.Resources = @(@{ ResourceType = 'Microsoft.Compute/virtualMachines'; Name = 'APP01' }) }
Assert-Throws { Test-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context } 'already exists' 'Existing VM is never redeployed'
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'already exists' 'An existing VM also blocks the deploy action'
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
Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -WhatIf
Assert-True ((& $module { $script:State.Reads + $script:State.Writes }) -eq 0) 'WhatIf makes no Azure calls'
& $module { $script:State.PackageFailure = $true }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'hash mismatch' 'Package tampering stops deployment before writes'
Assert-True ((& $module { $script:State.Writes }) -eq 0) 'Package failure leaves Azure untouched'
Reset-Fixtures
$result = Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false
Assert-True ($result.ProvisioningState -eq 'Succeeded' -and $result.RebootRequired) 'Successful guest result is returned with reboot requirement'
Assert-True ((& $module { $script:State.Writes }) -eq 2) 'Deployment and guest command each execute once'
Reset-Fixtures
& $module { $script:State.RunOutput = 'Execution completed without a structured package result.' }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'could not be verified' 'Missing guest marker is not reported as success'
Reset-Fixtures
& $module { $script:State.RunOutput += "`n" + $script:State.RunOutput }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'ambiguous' 'Multiple guest markers are rejected'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:bm90LWpzb24=' }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'result is invalid' 'Malformed guest JSON is rejected'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":false,"rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'packages failed' 'Guest failure overrides a successful Azure command status'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":"true","rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'packages failed' 'Guest success must be a Boolean'
Reset-Fixtures
& $module { $script:State.RunOutput = 'ASB_RESULT:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":true,"rebootRequired":false,"packages":[]}')) }
Assert-Throws { Invoke-BuilderDeployment -Plan $plan -AdminPassword $password -Context $context -Catalog @{} -Confirm:$false } 'incomplete' 'Missing package results cannot claim success'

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

Write-Output "PASS: $script:Passed Azure adapter checks (offline mocks; no Azure authentication or resources)."
Remove-Module $module.Name -Force
