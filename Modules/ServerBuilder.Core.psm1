#requires -Version 7.2
Set-StrictMode -Version Latest

$script:PlanFields = @(
    'SchemaVersion', 'SubscriptionId', 'TenantId', 'ResourceGroupName', 'Location',
    'VmName', 'VmSize', 'OsType', 'ImageOffer', 'ImageSku', 'AdminUsername', 'SshPublicKey',
    'SubnetId', 'OsDiskType', 'OsDiskSizeGB', 'RoleId', 'PackageIds', 'Tags', 'CreatedUtc'
)

function Get-PlanValue {
    param([AllowNull()][object]$Plan, [string]$Name)
    if ($null -eq $Plan) { return $null }
    if ($Plan -is [System.Collections.IDictionary]) { return ,$Plan[$Name] }
    $property = $Plan.PSObject.Properties[$Name]
    if ($null -ne $property) { return ,$property.Value }
    return $null
}

function Get-BuildOsType {
    <# Schema 1 always describes Windows; a missing OS in schema 2 is an error. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Plan)
    if ((Get-PlanValue $Plan 'SchemaVersion') -eq 1) { return 'Windows' }
    $osType = Get-PlanValue $Plan 'OsType'
    if ($osType -cnotin @('Windows', 'Linux')) { throw 'OsType must be Windows or Linux.' }
    return $osType
}

function Get-BuildImageReference {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Plan)
    $osType = Get-BuildOsType -Plan $Plan
    $offer = if ($osType -eq 'Windows') { 'WindowsServer' } else { Get-PlanValue $Plan 'ImageOffer' }
    [pscustomobject]@{
        Publisher = $(if ($osType -eq 'Windows') { 'MicrosoftWindowsServer' } else { 'Canonical' })
        Offer = $offer
        Sku = Get-PlanValue $Plan 'ImageSku'
        Version = 'latest'
    }
}

function Read-SshWireField {
    param([byte[]]$Data, [ref]$Offset)
    if ($Offset.Value -lt 0 -or ($Data.Length - $Offset.Value) -lt 4) { throw 'Truncated SSH field header.' }
    $index = [int]$Offset.Value
    [uint64]$length = [uint64]$Data[$index] * 16777216 + [uint64]$Data[$index + 1] * 65536 + [uint64]$Data[$index + 2] * 256 + [uint64]$Data[$index + 3]
    $Offset.Value += 4
    if ($length -gt ($Data.Length - $Offset.Value)) { throw 'Truncated SSH field body.' }
    $field = [byte[]]::new([int]$length)
    if ($length) { [Array]::Copy($Data, $Offset.Value, $field, 0, [int]$length) }
    $Offset.Value += [int]$length
    return ,$field
}

function Test-SshPositiveMpInt {
    param([byte[]]$Bytes)
    if ($Bytes.Length -eq 0 -or ($Bytes[0] -band 128)) { return $false }
    if ($Bytes[0] -eq 0 -and ($Bytes.Length -eq 1 -or ($Bytes[1] -band 128) -eq 0)) { return $false }
    return $true
}

function Test-BuildSshPublicKey {
    <# Parse SSH wire data, rather than accepting an arbitrary base64-looking string. #>
    param([AllowNull()][object]$PublicKey)
    $invalid = 'SshPublicKey must be a single OpenSSH RSA public key (at least 2048 bits) or ED25519 public key. Never supply a private key.'
    if ($PublicKey -isnot [string] -or $PublicKey.Length -gt 16384 -or
        $PublicKey -match '[\r\n\x00-\x08\x0B\x0C\x0E-\x1F\x7F]' -or $PublicKey -match 'PRIVATE KEY') { return $invalid }
    $match = [regex]::Match($PublicKey.Trim(), '^(?<type>ssh-rsa|ssh-ed25519)[ \t]+(?<data>[A-Za-z0-9+/]+={0,2})(?:[ \t]+[^\r\n]*)?$')
    if (-not $match.Success) { return $invalid }
    try {
        $bytes = [Convert]::FromBase64String($match.Groups['data'].Value)
        $offset = 0
        $wireType = [Text.Encoding]::ASCII.GetString((Read-SshWireField -Data $bytes -Offset ([ref]$offset)))
        if ($wireType -cne $match.Groups['type'].Value) { return $invalid }
        if ($wireType -eq 'ssh-ed25519') {
            $keyBytes = Read-SshWireField -Data $bytes -Offset ([ref]$offset)
            if ($keyBytes.Length -ne 32 -or @($keyBytes | Where-Object { $_ -ne 0 }).Count -eq 0) { return $invalid }
        } else {
            $exponent = Read-SshWireField -Data $bytes -Offset ([ref]$offset)
            $modulus = Read-SshWireField -Data $bytes -Offset ([ref]$offset)
            if (-not (Test-SshPositiveMpInt $exponent) -or -not (Test-SshPositiveMpInt $modulus)) { return $invalid }
            if (($exponent[-1] -band 1) -ne 1 -or ($exponent.Length -eq 1 -and $exponent[0] -lt 3) -or ($modulus[-1] -band 1) -ne 1) { return $invalid }
            $first = if ($modulus[0] -eq 0) { 1 } else { 0 }
            $leading = [int]$modulus[$first]
            $bits = ($modulus.Length - $first - 1) * 8
            while ($leading -gt 0) { $bits++; $leading = $leading -shr 1 }
            if ($bits -lt 2048) { return $invalid }
        }
        if ($offset -ne $bytes.Length) { return $invalid }
    } catch { return $invalid }
}

function Test-BuilderDataDisks {
    param($Disks, [string]$OsType)
    if ($Disks -isnot [array]) { 'DataDisks must be an array.'; return }
    if ($Disks.Count -gt 64) { 'Azure supports at most 64 data disks per VM.' }
    $targets = @{}
    for ($lun = 0; $lun -lt $Disks.Count; $lun++) {
        $disk = $Disks[$lun]
        $size = Get-PlanValue $disk 'SizeGiB'
        $type = Get-PlanValue $disk 'Type'
        $target = Get-PlanValue $disk 'Target'
        if (($size -isnot [int] -and $size -isnot [long]) -or $size -lt 1 -or $size -gt 32767) { "LUN $lun requires 1 to 32767 whole GiB." }
        if ($type -isnot [string] -or $type -cnotin 'StandardSSD_LRS','Premium_LRS') { "Unsupported disk type at LUN $lun." }
        if ($target -isnot [string]) { "LUN $lun requires a text target or an empty string for attachment only."; continue }
        if ($target -eq '') { continue }
        if ($OsType -eq 'Windows' -and $target -cnotmatch '^[E-Z]\z') { "LUN $lun requires a drive letter from E to Z." }
        if ($OsType -eq 'Linux' -and $target -cnotmatch '^/(data|srv|mnt)/[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}\z') { "LUN $lun requires a mount point such as /data/files, /srv/files or /mnt/files." }
        if ($targets.ContainsKey($target)) { "Duplicate disk target at LUN $lun." }
        $targets[$target] = $true
    }
}

function Test-BuildPlan {
    <# Returns zero or more error strings. Does not contact Azure. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$Plan)

    if ($null -eq $Plan -or ($Plan -isnot [System.Collections.IDictionary] -and $Plan -isnot [pscustomobject])) {
        'The build plan must be an object.'
        return
    }
    $schemaVersion = Get-PlanValue $Plan 'SchemaVersion'
    if ($schemaVersion -isnot [int] -and $schemaVersion -isnot [long]) { 'SchemaVersion must be an integer.' }
    elseif ($schemaVersion -notin @(1, 2, 3)) { 'SchemaVersion must be 1, 2 or 3.' }
    $osType = 'Windows'
    if ($schemaVersion -eq 1) {
        $legacyOs = Get-PlanValue $Plan 'OsType'
        $legacyOffer = Get-PlanValue $Plan 'ImageOffer'
        $legacyKey = Get-PlanValue $Plan 'SshPublicKey'
        if ($null -ne $legacyOs -and $legacyOs -cne 'Windows') { 'SchemaVersion 1 supports only Windows plans.' }
        if ($null -ne $legacyOffer -and $legacyOffer -cne 'WindowsServer') { 'SchemaVersion 1 supports only the WindowsServer image offer.' }
        if ($null -ne $legacyKey -and $legacyKey -cne '') { 'SchemaVersion 1 does not support SSH keys.' }
    } else {
        $osType = Get-PlanValue $Plan 'OsType'
        if ($osType -isnot [string] -or $osType -cnotin @('Windows', 'Linux')) { 'OsType must be Windows or Linux.' }
        if ((Get-PlanValue $Plan 'ImageOffer') -isnot [string]) { 'ImageOffer is required and must be text.' }
        if ((Get-PlanValue $Plan 'SshPublicKey') -isnot [string]) { 'SshPublicKey must be text (empty for Windows).' }
    }

    foreach ($name in @('SubscriptionId', 'TenantId')) {
        $value = Get-PlanValue $Plan $name
        $guid = [guid]::Empty
        if ($value -isnot [string] -or -not [guid]::TryParseExact([string]$value, 'D', [ref]$guid) -or $guid -eq [guid]::Empty) {
            "$name must be a non-empty GUID."
        }
    }
    foreach ($name in @('ResourceGroupName', 'Location', 'VmName', 'VmSize', 'ImageSku', 'AdminUsername', 'SubnetId', 'OsDiskType', 'RoleId', 'CreatedUtc')) {
        $value = Get-PlanValue $Plan $name
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { "$name is required and must be text." }
    }

    $resourceGroup = [string](Get-PlanValue $Plan 'ResourceGroupName')
    if ($resourceGroup -notmatch '^[\p{L}\p{Nd}_().-]{1,90}$' -or $resourceGroup.EndsWith('.')) {
        'ResourceGroupName must be 1-90 letters, numbers, underscores, parentheses, periods or hyphens and cannot end with a period.'
    }
    if ([string](Get-PlanValue $Plan 'Location') -notmatch '^[a-z][a-z0-9]{1,49}$') { 'Location must be an Azure region name such as australiaeast.' }

    $vmName = [string](Get-PlanValue $Plan 'VmName')
    if ($vmName -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?$' -or $vmName -match '^\d+$') {
        'VmName must be 1-15 letters, digits or hyphens, start and end with a letter or digit, and not be entirely numeric.'
    }
    if ([string](Get-PlanValue $Plan 'VmSize') -notmatch '^Standard_[A-Za-z0-9_]+$') { 'VmSize must be an Azure Standard VM SKU.' }
    if ($osType -eq 'Linux') {
        if ((Get-PlanValue $Plan 'ImageOffer') -cnotin @('ubuntu-24_04-lts', 'ubuntu-26_04-lts') -or (Get-PlanValue $Plan 'ImageSku') -cne 'server') {
            'Linux requires an Ubuntu Server 24.04 or 26.04 LTS offer and the server image SKU.'
        }
        Test-BuildSshPublicKey -PublicKey (Get-PlanValue $Plan 'SshPublicKey')
    } else {
        if ((Get-PlanValue $Plan 'ImageSku') -notin @('2022-datacenter-g2', '2025-datacenter-g2')) { 'Choose a supported Windows Server Gen2 image SKU.' }
        if ($schemaVersion -ge 2 -and (Get-PlanValue $Plan 'ImageOffer') -cne 'WindowsServer') { 'Windows requires the WindowsServer image offer.' }
        if ($schemaVersion -ge 2 -and (Get-PlanValue $Plan 'SshPublicKey') -cne '') { 'SshPublicKey must be empty for Windows.' }
    }

    $admin = [string](Get-PlanValue $Plan 'AdminUsername')
    $reserved = @('administrator','admin','user','user1','test','user2','test1','user3','admin1','1','123','a','actuser','adm','admin2','aspnet','backup','console','david','guest','john','owner','root','server','sql','support','support_388945a0','sys','test2','test3','user4','user5')
    if ($osType -eq 'Linux') {
        if ($admin -cnotmatch '^[a-z_][a-z0-9_-]{0,31}$' -or $admin -in $reserved) { 'Linux AdminUsername must be 1-32 lowercase letters, digits, underscores or hyphens, start with a letter or underscore, and not be an Azure-reserved name.' }
    } elseif ($admin -notmatch '^[A-Za-z][A-Za-z0-9_.-]{0,19}$' -or $admin.EndsWith('.') -or $admin -in $reserved) {
        'AdminUsername must be 1-20 characters, start with a letter, contain only letters, digits, underscores, periods or hyphens, not end in a period, and not be an Azure-reserved name.'
    }

    $subnetId = [string](Get-PlanValue $Plan 'SubnetId')
    $subnetPattern = '^/subscriptions/(?<subscription>[0-9a-fA-F-]{36})/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks/[^/]+/subnets/[^/]+$'
    if ($subnetId -notmatch $subnetPattern) { 'SubnetId must be a complete Azure virtual network subnet resource ID.' }
    elseif ($Matches.subscription -ne (Get-PlanValue $Plan 'SubscriptionId')) { 'The subnet must be in the selected subscription.' }

    if ((Get-PlanValue $Plan 'OsDiskType') -notin @('StandardSSD_LRS', 'Premium_LRS')) { 'OsDiskType must be StandardSSD_LRS or Premium_LRS.' }
    $diskSize = Get-PlanValue $Plan 'OsDiskSizeGB'
    $disks = Get-PlanValue $Plan 'DataDisks'
    if ($schemaVersion -eq 3) { Test-BuilderDataDisks $disks $osType }
    elseif ($null -ne $disks) { 'DataDisks requires schema version 3.' }
    $minimumDiskSize = if ($osType -eq 'Linux') { 30 } else { 127 }
    if (($diskSize -isnot [int] -and $diskSize -isnot [long]) -or $diskSize -lt $minimumDiskSize -or $diskSize -gt 4095) { "OsDiskSizeGB must be an integer between $minimumDiskSize and 4095." }
    if ([string](Get-PlanValue $Plan 'RoleId') -notmatch '^[a-z][a-z0-9-]{0,63}$') { 'RoleId must be a lowercase catalog identifier.' }

    $packageIds = Get-PlanValue $Plan 'PackageIds'
    if ($null -eq $packageIds -or $packageIds -is [string] -or $packageIds -isnot [System.Collections.IEnumerable]) { 'PackageIds must be an array, which may be empty.' }
    else {
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($id in $packageIds) {
            if ($id -isnot [string] -or $id -notmatch '^[a-z][a-z0-9-]{0,63}$') { 'Every package ID must be a lowercase catalog identifier.' }
            elseif (-not $seen.Add($id)) { "Duplicate package ID: $id." }
        }
    }

    $tags = Get-PlanValue $Plan 'Tags'
    if ($tags -isnot [System.Collections.IDictionary]) { 'Tags must be an object containing Environment and Owner.' }
    else {
        foreach ($required in @('Environment', 'Owner')) {
            if (-not $tags.Contains($required) -or $tags[$required] -isnot [string] -or [string]::IsNullOrWhiteSpace($tags[$required])) { "Tags.$required is required and must be text." }
        }
        if ($tags.Count -gt 48) { 'At most 48 custom tags are supported.' }
        foreach ($key in $tags.Keys) {
            if ($key -isnot [string] -or $key.Length -lt 1 -or $key.Length -gt 512 -or $key -match '[<>%&\\?/]' -or $key -match '^(microsoft|azure|windows)') { 'Tag names must satisfy Azure tag naming rules and cannot use a reserved prefix.' }
            if ($tags[$key] -isnot [string] -or $tags[$key].Length -gt 256) { 'Tag values must be strings of at most 256 characters.' }
        }
    }
    $created = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse([string](Get-PlanValue $Plan 'CreatedUtc'), [ref]$created)) { 'CreatedUtc must contain a valid timestamp.' }
}

function Copy-PublicBuildPlan {
    param([object]$Plan)
    $copy = [ordered]@{}
    foreach ($field in $script:PlanFields) { $copy[$field] = Get-PlanValue $Plan $field }
    $copy.SchemaVersion = 2
    if ((Get-PlanValue $Plan 'SchemaVersion') -eq 3) {
        $copy.SchemaVersion = 3
        $copy.DataDisks = @(foreach ($disk in $Plan.DataDisks) {
            [ordered]@{ SizeGiB=$disk.SizeGiB; Type=$disk.Type; Target=$disk.Target }
        })
    }
    $copy.OsType = Get-BuildOsType -Plan $Plan
    $copy.ImageOffer = (Get-BuildImageReference -Plan $Plan).Offer
    if ($copy.OsType -eq 'Windows') { $copy.SshPublicKey = '' }
    # Copy collections so caller mutations do not modify the returned plan.
    $packageIds = Get-PlanValue $Plan 'PackageIds'
    $copy.PackageIds = @($packageIds)
    $copy.Tags = [ordered]@{}
    $tags = Get-PlanValue $Plan 'Tags'
    if ($tags -is [System.Collections.IDictionary]) {
        foreach ($key in $tags.Keys) { $copy.Tags[$key] = $tags[$key] }
    }
    return $copy
}

function New-BuildParameters {
    <# SecureString is retained as a secure ARM parameter; it is never exported. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Plan, [AllowNull()][Security.SecureString]$AdminPassword)
    $errors = @(Test-BuildPlan -Plan $Plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    $osType = Get-BuildOsType -Plan $Plan
    if ($osType -eq 'Windows' -and ($null -eq $AdminPassword -or $AdminPassword.Length -lt 12 -or $AdminPassword.Length -gt 123)) { throw 'Windows administrator password must contain 12-123 characters. Azure also validates its complexity.' }
    $result = @{}
    foreach ($field in @('Location', 'VmName', 'VmSize', 'ImageSku', 'AdminUsername', 'SubnetId', 'OsDiskType', 'OsDiskSizeGB', 'Tags')) {
        $parameterName = [char]::ToLowerInvariant($field[0]) + $field.Substring(1)
        $result[$parameterName] = Get-PlanValue $Plan $field
    }
    if ($osType -eq 'Linux') {
        $result['imageOffer'] = (Get-BuildImageReference -Plan $Plan).Offer
        $result['sshPublicKey'] = (Get-PlanValue $Plan 'SshPublicKey').Trim()
    } else { $result['adminPassword'] = $AdminPassword }
    $result.dataDisks = @()
    if ($Plan.SchemaVersion -eq 3) {
        $result.dataDisks = @(for ($lun = 0; $lun -lt $Plan.DataDisks.Count; $lun++) {
            $disk = $Plan.DataDisks[$lun]
            @{
                name = "$($Plan.VmName)-data-$lun"; lun = $lun; diskSizeGB = $disk.SizeGiB
                managedDisk = @{ storageAccountType = $disk.Type }
                createOption = 'Empty'; deleteOption = 'Detach'; caching = 'None'
            }
        })
    }
    return $result
}

function Export-BuildPlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Plan, [Parameter(Mandatory)][string]$Path)
    $errors = @(Test-BuildPlan -Plan $Plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    $publicPlan = Copy-PublicBuildPlan -Plan $Plan
    $json = ConvertTo-Json -InputObject $publicPlan -Depth 12
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($Path), $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
}

function Import-BuildPlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -gt 1MB) { throw 'Choose a build plan JSON file smaller than 1 MB.' }
    $jsonParameters = @{ AsHashtable = $true; ErrorAction = 'Stop' }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonParameters.DateKind = 'String' }
    $plan = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json @jsonParameters
    # Older PowerShell versions automatically interpret ISO timestamps as DateTime.
    if ($plan -is [System.Collections.IDictionary] -and $plan['CreatedUtc'] -is [datetime]) { $plan['CreatedUtc'] = $plan['CreatedUtc'].ToUniversalTime().ToString('o') }
    $errors = @(Test-BuildPlan -Plan $plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    return (Copy-PublicBuildPlan -Plan $plan)
}

Export-ModuleMember -Function Test-BuildPlan, Test-BuilderDataDisks, New-BuildParameters, Export-BuildPlan, Import-BuildPlan, Get-BuildOsType, Get-BuildImageReference
