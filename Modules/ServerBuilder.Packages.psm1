Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-SafePackageScriptPath {
    param([Parameter(Mandatory)][string]$RootPath, [Parameter(Mandatory)][string]$RelativePath)
    if ([IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match '(^|[\\/])\.\.([\\/]|$)' -or
        [IO.Path]::GetExtension($RelativePath) -ne '.ps1') {
        throw "Package script must be a relative .ps1 path without parent traversal: $RelativePath"
    }
    $root = [IO.Path]::GetFullPath($RootPath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $full = [IO.Path]::GetFullPath((Join-Path $root $RelativePath))
    if (-not $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Package script is outside the catalog: $RelativePath"
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "Package script does not exist: $RelativePath" }
    # Refuse reparse points anywhere in the ancestry, including a linked catalog root.
    $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
    while ($null -ne $item) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Linked/reparse-point package paths are not permitted: $($item.FullName)"
        }
        if ($item -is [IO.FileInfo]) { $item = $item.Directory } else { $item = $item.Parent }
    }
    return $full
}

function Assert-PackageProperty {
    param([object]$Object, [string]$Name, [string]$Context)
    if ($null -eq $Object -or $null -eq $Object.PSObject.Properties[$Name]) {
        throw "$Context is missing '$Name'."
    }
}

function Import-PackageCatalog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CatalogPath)
    if (Test-Path -LiteralPath $CatalogPath -PathType Container) { $CatalogPath = Join-Path $CatalogPath 'catalog.json' }
    $catalogFile = (Get-Item -LiteralPath $CatalogPath -ErrorAction Stop).FullName
    $root = [IO.Path]::GetDirectoryName($catalogFile)
    $raw = Get-Content -LiteralPath $catalogFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    foreach ($property in @('schemaVersion', 'packages', 'roles')) { Assert-PackageProperty $raw $property 'Catalog' }
    if ($raw.schemaVersion -ne 1) { throw 'Only catalog schemaVersion 1 is supported.' }
    $packageMap = @{}
    $packages = @($raw.packages)
    foreach ($package in $packages) {
        foreach ($property in @('id','name','description','version','script','sha256','dependsOn','enabled')) {
            Assert-PackageProperty $package $property 'Package'
        }
        if ($package.id -cnotmatch '^[a-z][a-z0-9-]{0,31}$') { throw "Invalid package id: $($package.id)" }
        if ($packageMap.ContainsKey($package.id)) { throw "Duplicate package id: $($package.id)" }
        if ([string]::IsNullOrWhiteSpace($package.name) -or [string]::IsNullOrWhiteSpace($package.version)) {
            throw "Package '$($package.id)' needs a name and version."
        }
        if ($package.enabled -isnot [bool]) { throw "Package '$($package.id)' enabled must be a JSON boolean." }
        if ($package.dependsOn -isnot [array]) { throw "Package '$($package.id)' dependsOn must be a JSON array." }
        if ($package.sha256 -notmatch '^[a-fA-F0-9]{64}$') { throw "Package '$($package.id)' needs a SHA256 hash." }
        $scriptPath = Get-SafePackageScriptPath -RootPath $root -RelativePath $package.script
        if ((Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash -ne $package.sha256) {
            throw "Script hash mismatch for '$($package.id)'. Review the script and explicitly update the catalog hash."
        }
        $packageMap[$package.id] = $package
    }
    foreach ($package in $packages) {
        foreach ($dependency in @($package.dependsOn)) {
            if (-not $packageMap.ContainsKey([string]$dependency)) { throw "Package '$($package.id)' has missing dependency '$dependency'." }
            if ($package.enabled -and -not $packageMap[$dependency].enabled) { throw "Package '$($package.id)' depends on disabled package '$dependency'." }
        }
    }
    $roleIds = @{}
    foreach ($role in @($raw.roles)) {
        foreach ($property in @('id','name','description','packageIds')) { Assert-PackageProperty $role $property 'Role' }
        if ($role.id -cnotmatch '^[a-z][a-z0-9-]{0,31}$' -or $roleIds.ContainsKey($role.id)) { throw "Invalid or duplicate role id: $($role.id)" }
        if ($role.packageIds -isnot [array]) { throw "Role '$($role.id)' packageIds must be a JSON array." }
        foreach ($id in $role.packageIds) {
            if (-not $packageMap.ContainsKey([string]$id) -or -not $packageMap[$id].enabled) { throw "Role '$($role.id)' references missing or disabled package '$id'." }
        }
        $roleIds[$role.id] = $true
    }
    $catalog = [pscustomobject]@{
        SchemaVersion = 1
        CatalogPath = $catalogFile
        RootPath = $root
        Packages = $packages
        Roles = @($raw.roles)
    }
    # Validate dependency cycles for the complete catalog, including disabled entries.
    $state = @{}
    function Visit-CatalogDependency([string]$Id) {
        if ($state[$Id] -eq 'visiting') { throw "Package dependency cycle includes '$Id'." }
        if ($state[$Id] -eq 'done') { return }
        $state[$Id] = 'visiting'
        foreach ($dependency in @($packageMap[$Id].dependsOn)) { Visit-CatalogDependency $dependency }
        $state[$Id] = 'done'
    }
    foreach ($id in $packageMap.Keys) { Visit-CatalogDependency $id }
    return $catalog
}

function Resolve-BuildPackages {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Catalog, [AllowEmptyCollection()][string[]]$PackageIds = @())
    $map = @{}
    foreach ($package in $Catalog.Packages) { $map[$package.id] = $package }
    $state = @{}
    $ordered = [Collections.Generic.List[object]]::new()
    function Visit-BuildPackage([string]$Id) {
        if (-not $map.ContainsKey($Id)) { throw "Unknown package '$Id'." }
        if (-not $map[$Id].enabled) { throw "Package '$Id' is disabled." }
        if ($state[$Id] -eq 'visiting') { throw "Package dependency cycle includes '$Id'." }
        if ($state[$Id] -eq 'done') { return }
        $state[$Id] = 'visiting'
        foreach ($dependency in @($map[$Id].dependsOn)) { Visit-BuildPackage $dependency }
        $state[$Id] = 'done'
        $ordered.Add($map[$Id])
    }
    foreach ($id in $PackageIds) { Visit-BuildPackage $id }
    if ($ordered.Count -gt 20) { throw 'A build supports at most 20 packages, including dependencies, to keep Azure status output bounded.' }
    return $ordered.ToArray()
}

function New-PackageInstallScript {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Catalog, [AllowEmptyCollection()][string[]]$PackageIds = @())
    $resolved = @(Resolve-BuildPackages -Catalog $Catalog -PackageIds $PackageIds)
    $payload = @(
        foreach ($package in $resolved) {
            $scriptPath = Get-SafePackageScriptPath -RootPath $Catalog.RootPath -RelativePath $package.script
            # Read once, hash those exact bytes, then embed those same bytes (no hash/read race).
            $bytes = [IO.File]::ReadAllBytes($scriptPath)
            try { $sourceText = ([Text.UTF8Encoding]::new($false, $true)).GetString($bytes) }
            catch { throw "Package '$($package.id)' must use UTF-8 encoding." }
            if ($sourceText.Contains([char]0)) { throw "Package '$($package.id)' must use UTF-8 encoding, not UTF-16 or UTF-32." }
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actualHash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actualHash -ne $package.sha256) { throw "Script hash mismatch for '$($package.id)'; the package changed since the catalog was loaded." }
            [ordered]@{ id = $package.id; version = $package.version; sha256 = $actualHash; content = [Convert]::ToBase64String($bytes) }
        }
    )
    $json = ConvertTo-Json -InputObject $payload -Depth 8 -Compress
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $runner = @'
# Azure Server Builder generated package runner; compatible with Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$items = @([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json)
$results = New-Object 'Collections.Generic.List[object]'
$success = $true
$rebootRequired = $false
$logRoot = Join-Path $env:ProgramData 'AzureServerBuilder\Logs'
$runId = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$transcriptStarted = $false
try {
    New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
    Start-Transcript -Path (Join-Path $logRoot ($runId + '.log')) -Force | Out-Null
    $transcriptStarted = $true
    foreach ($item in $items) {
        if (-not $success) {
            $results.Add([pscustomobject]@{ id = $item.id; status = 'skipped'; message = 'Earlier package failed.' })
            continue
        }
        try {
            Write-Output ('Installing package ' + $item.id + ' version ' + $item.version)
            $bytes = [Convert]::FromBase64String($item.content)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actual -ne $item.sha256) { throw 'Embedded package hash mismatch.' }
            $source = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
            $output = @(& ([scriptblock]::Create($source)))
            for ($outputIndex = 0; $outputIndex -lt ($output.Count - 1); $outputIndex++) { Write-Output $output[$outputIndex] }
            $packageResult = $output | Select-Object -Last 1
            if ($null -eq $packageResult -or $null -eq $packageResult.PSObject.Properties['RebootRequired'] -or
                $packageResult.RebootRequired -isnot [bool]) {
                throw 'Package must return a final object with boolean RebootRequired and string Message.'
            }
            if ($null -eq $packageResult.PSObject.Properties['Message']) { throw 'Package result is missing Message.' }
            $rebootRequired = $rebootRequired -or $packageResult.RebootRequired
            $message = [string]$packageResult.Message
            Write-Output $message
            $results.Add([pscustomobject]@{ id = $item.id; status = 'succeeded'; message = $message })
        }
        catch {
            $success = $false
            Write-Output ('FAILED ' + $item.id + ': ' + $_.Exception.Message)
            $results.Add([pscustomobject]@{ id = $item.id; status = 'failed'; message = $_.Exception.Message })
        }
    }
}
catch {
    $success = $false
    Write-Output ('Package runner failed: ' + $_.Exception.Message)
}
finally {
    $fullResult = [ordered]@{ success = $success; rebootRequired = $rebootRequired; packages = @($results.ToArray()) }
    try {
        $fullResult | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $logRoot ($runId + '.json')) -Encoding UTF8 -ErrorAction Stop
    }
    catch { Write-Output ('Could not save package result log: ' + $_.Exception.Message) }
    if ($transcriptStarted) { try { Stop-Transcript | Out-Null } catch { } }
    # Azure Action Run Command returns only the last 4096 output bytes.
    # Keep all package IDs/statuses and bound the final sentinel to <3000 ASCII bytes.
    $compactResults = @($results.ToArray() | ForEach-Object {
        $shortMessage = [string]$_.message
        if ($shortMessage.Length -gt 32) { $shortMessage = $shortMessage.Substring(0,32) }
        [pscustomobject]@{ id = $_.id; status = $_.status; message = $shortMessage }
    })
    $summary = [ordered]@{ success = $success; rebootRequired = $rebootRequired; packages = $compactResults }
    $summaryJson = ConvertTo-Json -InputObject $summary -Depth 8 -Compress
    $summaryBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($summaryJson))
    if ($summaryBase64.Length -gt 2900) {
        foreach ($entry in $compactResults) { $entry.message = '' }
        $summaryJson = ConvertTo-Json -InputObject $summary -Depth 8 -Compress
        $summaryBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($summaryJson))
    }
    Write-Output ('ASB_RESULT:' + $summaryBase64)
}
if (-not $success) { exit 1 }
'@
    return $runner.Replace('__PAYLOAD__', $encoded)
}

Export-ModuleMember -Function Import-PackageCatalog, Resolve-BuildPackages, New-PackageInstallScript
