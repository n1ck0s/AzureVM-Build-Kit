#requires -Version 7.2
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Core.psm1') -Force
$script:assertions = 0
function Assert-True([bool]$Condition, [string]$Message) {
    $script:assertions++
    if (-not $Condition) { throw "Assertion failed: $Message" }
}
function New-TestPlan {
    return [ordered]@{
        SchemaVersion = 1
        SubscriptionId = '11111111-1111-1111-1111-111111111111'
        TenantId = '22222222-2222-2222-2222-222222222222'
        ResourceGroupName = 'rg-server-builds'
        Location = 'australiaeast'
        VmName = 'web-prod-01'
        VmSize = 'Standard_D2s_v5'
        ImageSku = '2022-datacenter-g2'
        AdminUsername = 'buildadmin'
        SubnetId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-prod/subnets/servers'
        OsDiskType = 'StandardSSD_LRS'
        OsDiskSizeGB = 127
        RoleId = 'web'
        PackageIds = @('iis')
        Tags = @{ Environment = 'Test'; Owner = 'Platform' }
        CreatedUtc = '2026-11-27T00:00:00Z'
    }
}

$plan = New-TestPlan
Assert-True (@(Test-BuildPlan $plan).Count -eq 0) 'Valid plan passes.'
Assert-True (@(Test-BuildPlan $null).Count -eq 1) 'Null plan returns a validation error.'
foreach ($bad in @('123', '-web', 'web-', 'web_prod', 'abcdefghijklmnop')) {
    $plan = New-TestPlan; $plan.VmName = $bad
    Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'VmName') "Invalid VM name $bad rejected."
}
foreach ($bad in @('admin', 'ADMINISTRATOR', 'root', 'user', 'name.', 'with space')) {
    $plan = New-TestPlan; $plan.AdminUsername = $bad
    Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'AdminUsername') "Invalid admin name $bad rejected."
}
$plan = New-TestPlan; $plan.SubscriptionId = 'not-a-guid'
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'SubscriptionId') 'Subscription GUID validated.'
$plan = New-TestPlan; $plan.SubnetId = $plan.SubnetId.Replace('11111111-', '33333333-')
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'selected subscription') 'Cross-subscription subnet rejected.'
$plan = New-TestPlan; $plan.SubnetId = 'servers'
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'SubnetId') 'Incomplete subnet ID rejected.'
$plan = New-TestPlan; $plan.OsDiskSizeGB = 20
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'OsDiskSizeGB') 'Disk smaller than image rejected.'
$plan = New-TestPlan; $plan.PackageIds = @('iis', 'iis')
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'Duplicate') 'Duplicate package rejected.'
$plan = New-TestPlan; $plan.Tags.Owner = ''
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'Tags.Owner') 'Missing ownership rejected.'
$plan = New-TestPlan; $plan.Tags.SecretObject = ConvertTo-SecureString 'never-write-this' -AsPlainText -Force
Assert-True ((@(Test-BuildPlan $plan) -join '|') -match 'Tag values') 'Non-string tag values rejected.'
$plan = New-TestPlan; $plan.PackageIds = @()
Assert-True (@(Test-BuildPlan $plan).Count -eq 0) 'Empty package list accepted.'

$plan = New-TestPlan
$password = ConvertTo-SecureString 'offline-test-only-not-a-real-secret' -AsPlainText -Force
$parameters = New-BuildParameters -Plan $plan -AdminPassword $password
Assert-True ($parameters.adminPassword -is [Security.SecureString]) 'Password remains SecureString.'
Assert-True ($parameters.vmName -eq $plan.VmName) 'VM name maps to template parameters.'
Assert-True ($parameters.Count -eq 10) 'Only template parameters returned.'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('AzureServerBuilder-Core-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $plan.AdminPassword = 'should-never-be-exported'
    $plan.Credential = $password
    Export-BuildPlan -Plan $plan -Path $temp
    $content = Get-Content -LiteralPath $temp -Raw
    Assert-True ($content -notmatch 'AdminPassword|Credential|should-never-be-exported') 'Only approved plan fields exported.'
    $roundTrip = Import-BuildPlan -Path $temp
    Assert-True ($roundTrip.VmName -eq $plan.VmName -and $roundTrip.PackageIds[0] -eq 'iis') 'Plan round trip preserves values.'
    Assert-True (@(Test-BuildPlan $roundTrip).Count -eq 0) 'Imported plan is valid.'
    [IO.File]::WriteAllText($temp, '{"SchemaVersion":99}')
    $rejected = $false
    try { Import-BuildPlan -Path $temp | Out-Null } catch { $rejected = $true }
    Assert-True $rejected 'Invalid imported plan rejected.'
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    $password.Dispose()
}

$template = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Templates/windows-vm.json') -Raw | ConvertFrom-Json -AsHashtable
$vm = @($template.resources | Where-Object type -eq 'Microsoft.Compute/virtualMachines')[0]
$nic = @($template.resources | Where-Object type -eq 'Microsoft.Network/networkInterfaces')[0]
$nsg = @($template.resources | Where-Object type -eq 'Microsoft.Network/networkSecurityGroups')[0]
Assert-True ($template.parameters.adminPassword.type -eq 'securestring') 'ARM password parameter is secure.'
Assert-True (-not $template.parameters.adminPassword.Contains('defaultValue')) 'No password default in ARM.'
Assert-True (@($template.resources | Where-Object type -eq 'Microsoft.Network/publicIPAddresses').Count -eq 0) 'No public IP created.'
Assert-True (-not $nic.properties.ipConfigurations[0].properties.Contains('publicIPAddress')) 'NIC has no public IP.'
Assert-True ($nsg.properties.securityRules[0].properties.access -eq 'Deny') 'Internet inbound denied.'
Assert-True ($vm.identity.type -eq 'SystemAssigned') 'Managed identity enabled.'
Assert-True ($vm.properties.securityProfile.securityType -eq 'TrustedLaunch') 'Trusted Launch enabled.'
Assert-True ($vm.properties.securityProfile.uefiSettings.secureBootEnabled -and $vm.properties.securityProfile.uefiSettings.vTpmEnabled) 'Secure Boot and vTPM enabled.'
Assert-True ($vm.properties.osProfile.windowsConfiguration.patchSettings.patchMode -eq 'AutomaticByOS') 'OS patching configured.'
Assert-True ($vm.properties.storageProfile.osDisk.deleteOption -eq 'Detach') 'OS disk retained if VM is deleted.'
Assert-True ($vm.properties.diagnosticsProfile.bootDiagnostics.enabled) 'Managed boot diagnostics enabled.'
Write-Output "Core: $script:assertions assertions passed. No Azure resources were accessed."
