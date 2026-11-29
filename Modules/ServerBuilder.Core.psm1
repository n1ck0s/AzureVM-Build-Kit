#requires -Version 7.2
Set-StrictMode -Version Latest

$script:PlanFields = @(
    'SchemaVersion', 'SubscriptionId', 'TenantId', 'ResourceGroupName', 'Location',
    'VmName', 'VmSize', 'ImageSku', 'AdminUsername', 'SubnetId', 'OsDiskType',
    'OsDiskSizeGB', 'RoleId', 'PackageIds', 'Tags', 'CreatedUtc'
)

function Get-PlanValue {
    param([AllowNull()][object]$Plan, [string]$Name)
    if ($null -eq $Plan) { return $null }
    if ($Plan -is [System.Collections.IDictionary]) { return ,$Plan[$Name] }
    $property = $Plan.PSObject.Properties[$Name]
    if ($null -ne $property) { return ,$property.Value }
    return $null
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
    if ($schemaVersion -isnot [int] -and $schemaVersion -isnot [long]) { 'SchemaVersion must be the integer 1.' }
    elseif ($schemaVersion -ne 1) { 'SchemaVersion must be 1.' }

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
    if ((Get-PlanValue $Plan 'ImageSku') -notin @('2022-datacenter-g2', '2025-datacenter-g2')) { 'Choose a supported Windows Server Gen2 image SKU.' }

    $admin = [string](Get-PlanValue $Plan 'AdminUsername')
    $reserved = @('administrator','admin','user','user1','test','user2','test1','user3','admin1','1','123','a','actuser','adm','admin2','aspnet','backup','console','david','guest','john','owner','root','server','sql','support','support_388945a0','sys','test2','test3','user4','user5')
    if ($admin -notmatch '^[A-Za-z][A-Za-z0-9_.-]{0,19}$' -or $admin.EndsWith('.') -or $admin -in $reserved) {
        'AdminUsername must be 1-20 characters, start with a letter, contain only letters, digits, underscores, periods or hyphens, not end in a period, and not be an Azure-reserved name.'
    }

    $subnetId = [string](Get-PlanValue $Plan 'SubnetId')
    $subnetPattern = '^/subscriptions/(?<subscription>[0-9a-fA-F-]{36})/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks/[^/]+/subnets/[^/]+$'
    if ($subnetId -notmatch $subnetPattern) { 'SubnetId must be a complete Azure virtual network subnet resource ID.' }
    elseif ($Matches.subscription -ne (Get-PlanValue $Plan 'SubscriptionId')) { 'The subnet must be in the selected subscription.' }

    if ((Get-PlanValue $Plan 'OsDiskType') -notin @('StandardSSD_LRS', 'Premium_LRS')) { 'OsDiskType must be StandardSSD_LRS or Premium_LRS.' }
    $diskSize = Get-PlanValue $Plan 'OsDiskSizeGB'
    if (($diskSize -isnot [int] -and $diskSize -isnot [long]) -or $diskSize -lt 127 -or $diskSize -gt 4095) { 'OsDiskSizeGB must be an integer between 127 and 4095.' }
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
    param([Parameter(Mandatory)][object]$Plan, [Parameter(Mandatory)][Security.SecureString]$AdminPassword)
    $errors = @(Test-BuildPlan -Plan $Plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    if ($AdminPassword.Length -lt 12 -or $AdminPassword.Length -gt 123) { throw 'Administrator password must contain 12-123 characters. Azure also validates its complexity.' }
    $result = @{}
    foreach ($field in @('Location', 'VmName', 'VmSize', 'ImageSku', 'AdminUsername', 'SubnetId', 'OsDiskType', 'OsDiskSizeGB', 'Tags')) {
        $parameterName = [char]::ToLowerInvariant($field[0]) + $field.Substring(1)
        $result[$parameterName] = Get-PlanValue $Plan $field
    }
    $result['adminPassword'] = $AdminPassword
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

Export-ModuleMember -Function Test-BuildPlan, New-BuildParameters, Export-BuildPlan, Import-BuildPlan
