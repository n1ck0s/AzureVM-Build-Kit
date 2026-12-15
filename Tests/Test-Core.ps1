#requires -Version 7.2
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Core.psm1') -Force
$script:assertions = 0
function Assert-True([bool]$Condition, [string]$Message) {
    $script:assertions++
    if (-not $Condition) { throw "Assertion failed: $Message" }
}
function Assert-Throws([scriptblock]$Action, [string]$Message) {
    $rejected = $false
    try { & $Action | Out-Null } catch { $rejected = $true }
    Assert-True $rejected $Message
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
Assert-True ($parameters.Count -eq 11) 'Only template parameters returned.'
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

# Schema 2 and Linux tests. Fixtures contain only public keys; no key files are written.
$script:ed25519Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea offline-public-test-key'
function New-LinuxTestPlan {
    $linuxPlan = New-TestPlan
    $linuxPlan.SchemaVersion = 2
    $linuxPlan.OsType = 'Linux'
    $linuxPlan.ImageOffer = 'ubuntu-24_04-lts'
    $linuxPlan.ImageSku = 'server'
    $linuxPlan.SshPublicKey = $script:ed25519Key
    $linuxPlan.OsDiskSizeGB = 30
    $linuxPlan.AdminUsername = 'azureuser'
    $linuxPlan.PackageIds = @()
    return $linuxPlan
}
function ConvertTo-TestSshField([byte[]]$Bytes) {
    $length = [uint32]$Bytes.Length
    return ,([byte[]](@([byte](($length -shr 24) -band 255), [byte](($length -shr 16) -band 255), [byte](($length -shr 8) -band 255), [byte]($length -band 255)) + $Bytes))
}
function ConvertTo-TestMpInt([byte[]]$Bytes) {
    if ($Bytes[0] -band 128) { return ,([byte[]](@(0) + $Bytes)) }
    return ,$Bytes
}
function New-TestRsaKey([int]$Bits) {
    $rsa = [Security.Cryptography.RSA]::Create($Bits)
    try {
        $public = $rsa.ExportParameters($false)
        $data = [byte[]]((ConvertTo-TestSshField ([Text.Encoding]::ASCII.GetBytes('ssh-rsa'))) +
            (ConvertTo-TestSshField (ConvertTo-TestMpInt $public.Exponent)) +
            (ConvertTo-TestSshField (ConvertTo-TestMpInt $public.Modulus)))
        return 'ssh-rsa ' + [Convert]::ToBase64String($data) + ' offline-rsa-public-test-key'
    } finally { $rsa.Dispose() }
}

$legacy = New-TestPlan
Assert-True ((Get-BuildOsType $legacy) -eq 'Windows') 'Legacy plans default to Windows.'
$legacyImage = Get-BuildImageReference $legacy
Assert-True ($legacyImage.Publisher -eq 'MicrosoftWindowsServer' -and $legacyImage.Offer -eq 'WindowsServer') 'Legacy image reference stays Windows.'
$legacy.OsType = 'Linux'
Assert-True ((@(Test-BuildPlan $legacy) -join '|') -match 'SchemaVersion 1 supports only Windows') 'Legacy schema cannot be used to smuggle Linux settings.'
$legacy = New-TestPlan; $legacy.SshPublicKey = $script:ed25519Key
Assert-True ((@(Test-BuildPlan $legacy) -join '|') -match 'does not support SSH') 'Legacy schema rejects nonempty SSH settings.'
$windowsV2 = New-TestPlan; $windowsV2.SchemaVersion = 2
Assert-True (@(Test-BuildPlan $windowsV2).Count -gt 0) 'Schema 2 requires explicit OS fields.'
$windowsV2.OsType = 'Windows'; $windowsV2.ImageOffer = 'WindowsServer'; $windowsV2.SshPublicKey = ''
Assert-True (@(Test-BuildPlan $windowsV2).Count -eq 0) 'Explicit schema 2 Windows plan accepted.'
Assert-Throws { New-BuildParameters $windowsV2 } 'Windows still requires an administrator password.'
$windowsV2.SshPublicKey = $script:ed25519Key
Assert-True ((@(Test-BuildPlan $windowsV2) -join '|') -match 'must be empty for Windows') 'Windows plans cannot export accidentally pasted key material.'

$linux = New-LinuxTestPlan
Assert-True (@(Test-BuildPlan $linux).Count -eq 0) 'Ubuntu 24.04 plan with a genuine ED25519 public wire blob accepted.'
$image = Get-BuildImageReference $linux
Assert-True ($image.Publisher -ceq 'Canonical' -and $image.Offer -ceq 'ubuntu-24_04-lts' -and $image.Sku -ceq 'server' -and $image.Version -ceq 'latest') 'Linux image reference resolves official Canonical URN.'
$linux.ImageOffer = 'ubuntu-26_04-lts'
Assert-True (@(Test-BuildPlan $linux).Count -eq 0) 'Ubuntu 26.04 LTS offer accepted.'
$linux.ImageOffer = 'ubuntu-26_10'
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'LTS offer') 'Unapproved interim Ubuntu offer rejected.'
$linux = New-LinuxTestPlan; $linux.ImageSku = 'server-arm64'
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'image SKU') 'ARM64 image cannot enter the x64 workflow.'
$linux = New-LinuxTestPlan; $linux.OsType = 'linux'
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'OsType') 'OS values use explicit canonical spelling.'
foreach ($badUser in @('root', 'admin', 'AzureUser', 'with.dot', '-azureuser', 'user;id')) {
    $linux = New-LinuxTestPlan; $linux.AdminUsername = $badUser
    Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'AdminUsername') "Linux username $badUser rejected."
}
$linux = New-LinuxTestPlan; $linux.OsDiskSizeGB = 29
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'OsDiskSizeGB') 'Linux OS disk smaller than 30 GiB rejected.'

$wire = [Convert]::FromBase64String(($script:ed25519Key -split ' ')[1])
$key31 = [byte[]]((ConvertTo-TestSshField ([Text.Encoding]::ASCII.GetBytes('ssh-ed25519'))) + (ConvertTo-TestSshField ([byte[]](1..31))))
$badKeys = @(
    '', '-----BEGIN OPENSSH PRIVATE KEY-----', ($script:ed25519Key + "`nsecond-key"),
    'ssh-ed25519 ****', 'ssh-ed25519 bm90LWFuLXNzaC1rZXk=',
    ($script:ed25519Key.Replace('ssh-ed25519 ', 'ssh-rsa ')),
    ('ssh-ed25519 ' + [Convert]::ToBase64String($wire[0..($wire.Length - 2)])),
    ('ssh-ed25519 ' + [Convert]::ToBase64String([byte[]]($wire + @(0)))),
    ('ssh-ed25519 ' + [Convert]::ToBase64String($key31)),
    'ssh-ed25519 /////w=='
)
foreach ($badKey in $badKeys) {
    $linux = New-LinuxTestPlan; $linux.SshPublicKey = $badKey
    Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'SshPublicKey') 'Malformed, truncated, multi-line or private SSH key material rejected.'
}
$linux = New-LinuxTestPlan; $linux.SshPublicKey = @($script:ed25519Key)
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'SshPublicKey') 'An array cannot masquerade as a public-key string.'
$linux = New-LinuxTestPlan; $linux.SshPublicKey = New-TestRsaKey 2048
Assert-True (@(Test-BuildPlan $linux).Count -eq 0) 'Generated 2048-bit RSA public key accepted.'
$linux.SshPublicKey = New-TestRsaKey 1024
Assert-True ((@(Test-BuildPlan $linux) -join '|') -match 'SshPublicKey') '1024-bit RSA public key rejected.'
$linux = New-LinuxTestPlan
$linuxParameters = New-BuildParameters -Plan $linux -AdminPassword $null
Assert-True (-not $linuxParameters.ContainsKey('adminPassword') -and $linuxParameters.sshPublicKey -ceq $script:ed25519Key) 'Linux uses SSH and never receives a password parameter.'
Assert-True ($linuxParameters.imageOffer -ceq 'ubuntu-24_04-lts' -and $linuxParameters.Count -eq 12) 'Linux parameter set matches its template.'
$ignoredPassword = ConvertTo-SecureString 'test-only-not-used-for-linux' -AsPlainText -Force
try {
    Assert-True (-not (New-BuildParameters -Plan $linux -AdminPassword $ignoredPassword).ContainsKey('adminPassword')) 'Even an explicitly supplied password cannot enable Linux password authentication.'
} finally { $ignoredPassword.Dispose() }

$temp = Join-Path ([IO.Path]::GetTempPath()) ('AzureServerBuilder-Linux-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    [IO.File]::WriteAllText($temp, ((New-TestPlan) | ConvertTo-Json -Depth 12))
    $migrated = Import-BuildPlan $temp
    Assert-True ($migrated.SchemaVersion -eq 2 -and $migrated.OsType -ceq 'Windows' -and $migrated.ImageOffer -ceq 'WindowsServer' -and $migrated.SshPublicKey -ceq '') 'Raw legacy JSON imports as an explicit schema 2 Windows plan.'
    Assert-True (@(Test-BuildPlan $migrated).Count -eq 0) 'Migrated legacy plan remains valid.'
    Export-BuildPlan -Plan (New-TestPlan) -Path $temp
    $saved = Get-Content -LiteralPath $temp -Raw | ConvertFrom-Json
    Assert-True ($saved.SchemaVersion -eq 2 -and $saved.OsType -ceq 'Windows') 'Export upgrades legacy plans to the current schema.'
    $linux.AdminPassword = 'must-not-appear-in-export'
    $linux.SshPrivateKey = 'must-not-appear-in-export'
    Export-BuildPlan -Plan $linux -Path $temp
    $content = Get-Content -LiteralPath $temp -Raw
    Assert-True ($content -notmatch 'AdminPassword|SshPrivateKey|must-not-appear-in-export') 'Linux export excludes password and private-key fields.'
    $importedLinux = Import-BuildPlan $temp
    $withDisks = @{} + $linux
    $withDisks.SchemaVersion = 3
    $withDisks.DataDisks = @(@{ SizeGiB=128; Type='StandardSSD_LRS'; Target='/data/files'; Token='omit-this' }, @{ SizeGiB=512; Type='Premium_LRS'; Target='' })
    Export-BuildPlan -Plan $withDisks -Path $temp
    $copy = Import-BuildPlan $temp
    $managed = (New-BuildParameters -Plan $copy).dataDisks
    Assert-True ($copy.DataDisks[0].Target -eq '/data/files' -and $managed.Count -eq 2 -and $managed[1].lun -eq 1 -and $managed[1].createOption -eq 'Empty' -and $managed[1].deleteOption -eq 'Detach' -and (Get-Content $temp -Raw) -notmatch 'omit-this') 'Disk plans preserve allowed fields and create empty retained disks.'
    foreach ($bad in '/data/files','/etc','/data/../root','E','/srv/a;id') {
        $withDisks.DataDisks[1].Target = $bad
        Assert-Throws { New-BuildParameters $withDisks } 'Reject unsafe or duplicate mount point.'
    }
    Assert-True (@(Test-BuilderDataDisks @(@{SizeGiB=0;Type='Invalid';Target='C'}) Windows).Count -eq 3) 'Reject reserved drive, invalid size and unsupported disk.'
    Assert-True ($importedLinux.SchemaVersion -eq 2 -and $importedLinux.OsType -ceq 'Linux' -and $importedLinux.SshPublicKey -ceq $script:ed25519Key) 'Linux public key survives export/import exactly.'
    Assert-True (@(Test-BuildPlan $importedLinux).Count -eq 0) 'Imported Linux plan remains valid.'
} finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }

$linuxTemplate = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Templates/linux-vm.json') -Raw | ConvertFrom-Json -AsHashtable
$linuxVm = @($linuxTemplate.resources | Where-Object type -eq 'Microsoft.Compute/virtualMachines')[0]
$linuxNic = @($linuxTemplate.resources | Where-Object type -eq 'Microsoft.Network/networkInterfaces')[0]
Assert-True (-not $linuxTemplate.parameters.Contains('adminPassword') -and -not $linuxVm.properties.osProfile.Contains('adminPassword')) 'Linux template has no password parameter or property.'
Assert-True (-not $linuxVm.properties.osProfile.Contains('windowsConfiguration')) 'Linux template excludes Windows settings.'
Assert-True ($linuxVm.properties.osProfile.linuxConfiguration.disablePasswordAuthentication -and $linuxVm.properties.osProfile.linuxConfiguration.provisionVMAgent) 'Linux template enables key-only authentication and the guest agent.'
Assert-True ($linuxVm.properties.osProfile.linuxConfiguration.ssh.publicKeys[0].path -ceq "[concat('/home/', parameters('adminUsername'), '/.ssh/authorized_keys')]") 'SSH public key is installed in the selected admin home.'
Assert-True ($linuxVm.properties.storageProfile.imageReference.publisher -ceq 'Canonical' -and $linuxVm.properties.storageProfile.osDisk.osType -ceq 'Linux') 'Linux image and OS disk use correct platform.'
Assert-True ($linuxVm.properties.securityProfile.securityType -eq 'TrustedLaunch' -and $linuxVm.properties.securityProfile.uefiSettings.secureBootEnabled -and $linuxVm.properties.securityProfile.uefiSettings.vTpmEnabled) 'Linux preserves Trusted Launch security.'
Assert-True ($linuxVm.identity.type -eq 'SystemAssigned' -and $linuxVm.properties.storageProfile.osDisk.deleteOption -eq 'Detach') 'Linux preserves managed identity and disk retention.'
Assert-True (@($linuxTemplate.resources | Where-Object type -eq 'Microsoft.Network/publicIPAddresses').Count -eq 0 -and -not $linuxNic.properties.ipConfigurations[0].properties.Contains('publicIPAddress')) 'Linux VM remains on a private NIC.'
Assert-True (@(Compare-Object @($linuxParameters.Keys | Sort-Object) @($linuxTemplate.parameters.Keys | Sort-Object)).Count -eq 0) 'Every emitted Linux parameter is consumed by its ARM template.'
Write-Output "Core: $script:assertions assertions passed. No Azure resources were accessed."
