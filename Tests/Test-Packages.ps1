[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'Modules\ServerBuilder.Packages.psm1') -Force
$script:passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:passed++
}
function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Message) {
    $caught = $null
    try { & $Action | Out-Null } catch { $caught = $_ }
    Assert-True ($null -ne $caught -and $caught.Exception.Message -match $Pattern) $Message
}
function Write-TestCatalog([string]$Path, [object[]]$Packages, [object[]]$Roles = @()) {
    [ordered]@{ schemaVersion = 1; packages = $Packages; roles = $Roles } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
}
function New-TestPackage([string]$Root, [string]$Id, [string[]]$Dependencies = @(), [string]$Source = '[pscustomobject]@{ RebootRequired = $false; Message = ''Test package'' }') {
    $file = Join-Path $Root ($Id + '.ps1')
    Set-Content -LiteralPath $file -Value $Source -Encoding utf8
    [pscustomobject]@{ id=$Id; name=$Id; description='Offline test'; version='1.0.0'; script=($Id + '.ps1'); sha256=(Get-FileHash -LiteralPath $file).Hash; dependsOn=@($Dependencies); enabled=$true }
}
function Invoke-TestRunner([string]$Source, [string]$Root) {
    $runnerPath = Join-Path $Root 'runner.ps1'
    Set-Content -LiteralPath $runnerPath -Value $Source -Encoding utf8
    $oldProgramData = $env:ProgramData
    try {
        $env:ProgramData = Join-Path $Root 'guest-data'
        $guestPowerShell = Join-Path $PSHOME 'pwsh.exe'
        $output = @(& $guestPowerShell -NoLogo -NoProfile -File $runnerPath 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $env:ProgramData = $oldProgramData }
    $sentinels = @($output | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^ASB_RESULT:' })
    Assert-True ($sentinels.Count -eq 1) ('Guest runner emits exactly one final sentinel. Output: ' + ($output -join "`n"))
    Assert-True ($sentinels[0].Length -lt 3000) 'Guest result remains within bounded Azure output'
    $result = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($sentinels[0].Substring(11))) | ConvertFrom-Json
    [pscustomobject]@{ Result=$result; ExitCode=$code; Output=$output }
}

function Invoke-MockedFeaturePackage([string]$Path, [bool]$AlreadyInstalled, [string]$RestartNeeded) {
    $featureMockState = @{ Calls = 0 }
    function Import-Module { param([string]$Name, [string]$ErrorAction) }
    function Get-WindowsFeature { param([string]$Name, [string]$ErrorAction) [pscustomobject]@{ Installed = $AlreadyInstalled } }
    function Install-WindowsFeature {
        param([string]$Name, [switch]$IncludeManagementTools, [string]$ErrorAction)
        $featureMockState.Calls++
        [pscustomobject]@{ Success = $true; RestartNeeded = $RestartNeeded }
    }
    $result = & $Path
    [pscustomobject]@{ Result = $result; InstallCalls = $featureMockState.Calls }
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('AsbPackages-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
try {
    $bundled = Import-PackageCatalog -CatalogPath (Join-Path $project 'Catalog')
    Assert-True ($bundled.Packages.Count -eq 5) 'Five bundled Windows/Linux packages load with verified hashes'
    Assert-True ($bundled.Roles.Count -eq 7) 'Seven Windows/Linux role presets load'
    Assert-True ((Get-PackageOsType $bundled.Packages[0]) -eq 'Windows') 'Old package manifests default to Windows'
    Assert-True ((Get-PackageOsType @{osType='Linux'}) -eq 'Linux') 'OS metadata helper accepts dictionary objects'
    Assert-Throws { Get-PackageOsType ([pscustomobject]@{osType='Plan9'}) } 'Invalid osType' 'Unknown package operating systems are rejected'
    Assert-True ((@(Resolve-BuildPackages $bundled @('nginx') -OsType Linux).id -join ',') -eq 'ubuntu-base-tools,nginx') 'Ubuntu packages resolve compatible dependencies'
    Assert-Throws { Resolve-BuildPackages $bundled @('nginx') } 'not compatible' 'Default Windows resolution rejects Linux packages'
    Assert-Throws { Resolve-BuildPackages $bundled @('iis') -OsType Linux } 'not compatible' 'Linux resolution rejects Windows packages'
    Assert-True (@(Resolve-BuildPackages -Catalog $bundled -PackageIds @()).Count -eq 0) 'An empty package selection is valid'
    Assert-Throws { Resolve-BuildPackages -Catalog $bundled -PackageIds @('missing') } 'Unknown package' 'Unknown selections are rejected'
    foreach ($package in @($bundled.Packages | Where-Object { (Get-PackageOsType $_) -eq 'Windows' })) {
        $path = Join-Path $bundled.RootPath $package.script
        $mock = Invoke-MockedFeaturePackage $path $true 'No'
        Assert-True ($mock.InstallCalls -eq 0 -and -not $mock.Result.RebootRequired) ('Installed feature is idempotent: ' + $package.id)
        $mock = Invoke-MockedFeaturePackage $path $false 'Yes'
        Assert-True ($mock.InstallCalls -eq 1 -and $mock.Result.RebootRequired) ('Feature installation reports a required restart: ' + $package.id)
    }

    $catalogPath = Join-Path $testRoot 'catalog.json'
    $base = New-TestPackage $testRoot 'base'
    $dependent = New-TestPackage $testRoot 'dependent' @('base')
    Write-TestCatalog $catalogPath @($dependent, $base)
    $catalog = Import-PackageCatalog $catalogPath
    $resolved = @(Resolve-BuildPackages $catalog @('dependent','base'))
    Assert-True (($resolved.id -join ',') -eq 'base,dependent') 'Dependencies install first and are deduplicated'

    $run = Invoke-TestRunner (New-PackageInstallScript $catalog @('dependent')) $testRoot
    Assert-True ($run.ExitCode -eq 0 -and $run.Result.success) 'Safe offline packages complete successfully'
    Assert-True (($run.Result.packages.id -join ',') -eq 'base,dependent') 'Guest runner preserves dependency order'
    Assert-True (-not $run.Result.rebootRequired) 'No reboot is reported when none is required'
    $emptyRun = Invoke-TestRunner (New-PackageInstallScript $catalog @()) $testRoot
    Assert-True ($emptyRun.Result.success -and @($emptyRun.Result.packages).Count -eq 0) 'An empty guest build returns success'

    Add-Content -LiteralPath (Join-Path $testRoot 'base.ps1') -Value '# changed after import'
    Assert-Throws { New-PackageInstallScript $catalog @('base') } 'hash mismatch' 'Changes after catalog loading are blocked'
    Assert-Throws { Import-PackageCatalog $catalogPath } 'hash mismatch' 'Catalog import rejects changed scripts'
    $base = New-TestPackage $testRoot 'base'

    $traversal = New-TestPackage $testRoot 'traversal'
    $traversal.script = '../outside.ps1'
    Write-TestCatalog $catalogPath @($traversal)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'parent traversal' 'Parent traversal is rejected'
    $traversal.script = (Join-Path $testRoot 'traversal.ps1')
    Write-TestCatalog $catalogPath @($traversal)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'relative .ps1' 'Absolute script paths are rejected'

    Write-TestCatalog $catalogPath @($base, $base)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'Duplicate package' 'Duplicate IDs are rejected'
    $base.dependsOn = @('missing')
    Write-TestCatalog $catalogPath @($base)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'missing dependency' 'Missing dependencies are rejected'
    $base.dependsOn = @('dependent')
    Write-TestCatalog $catalogPath @($base,$dependent)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'cycle' 'Dependency cycles are rejected'
    $base.dependsOn = @()
    $base.enabled = $false
    Write-TestCatalog $catalogPath @($base,$dependent)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'disabled package' 'Enabled packages cannot require disabled dependencies'
    $base.enabled = $true

    $linuxFile = Join-Path $testRoot 'linux-test.sh'
    [IO.File]::WriteAllText($linuxFile, "#!/bin/bash`nprintf '%s\n' 'ASB_PACKAGE_RESULT:{`"rebootRequired`":false,`"message`":`"test`"}'`n", [Text.UTF8Encoding]::new($false))
    $linuxPackage = [pscustomobject]@{ id='linux-test'; name='Linux test'; description='Offline'; version='1.0.0'; script='linux-test.sh'; sha256=(Get-FileHash $linuxFile).Hash; dependsOn=@(); enabled=$true; osType='Linux' }
    $base.dependsOn = @('linux-test')
    Write-TestCatalog $catalogPath @($base,$linuxPackage)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'cross-OS dependency' 'Cross-OS dependency references are rejected'
    $base.dependsOn = @()
    Write-TestCatalog $catalogPath @($base,$linuxPackage) @([pscustomobject]@{id='bad-role';name='Bad';description='Cross OS';packageIds=@('linux-test')})
    Assert-Throws { Import-PackageCatalog $catalogPath } 'cross-OS package' 'Legacy Windows roles cannot select Linux packages'
    $linuxPackage.script = 'base.ps1'
    $linuxPackage.sha256 = $base.sha256
    Write-TestCatalog $catalogPath @($linuxPackage)
    Assert-Throws { Import-PackageCatalog $catalogPath } 'relative .sh' 'Linux packages must use shell script extensions'
    $linuxPackage.script = 'linux-test.sh'
    [IO.File]::WriteAllText($linuxFile, "#!/bin/bash`r`nprintf ok`r`n", [Text.UTF8Encoding]::new($false))
    $linuxPackage.sha256 = (Get-FileHash $linuxFile).Hash
    Write-TestCatalog $catalogPath @($linuxPackage)
    $linuxCatalog = Import-PackageCatalog $catalogPath
    Assert-Throws { New-PackageInstallScript $linuxCatalog @('linux-test') -OsType Linux } 'LF line endings' 'CRLF Linux scripts are blocked before deployment'

    $crlfModulePath = Join-Path $testRoot 'Packages-Crlf.psm1'
    $modulePath = Join-Path $project 'Modules\ServerBuilder.Packages.psm1'
    $moduleSource = [IO.File]::ReadAllText($modulePath)
    [IO.File]::WriteAllText($crlfModulePath, ([regex]::Replace($moduleSource, '\r?\n', "`r`n")), [Text.UTF8Encoding]::new($false))
    try {
        Import-Module $crlfModulePath -Force
        $linuxRunner = New-PackageInstallScript $bundled @('nginx') -OsType Linux
        Assert-True (-not $linuxRunner.Contains("`r")) 'Linux runner remains LF-only when the host module uses CRLF'
    }
    finally {
        Remove-Module 'Packages-Crlf' -Force
        Import-Module $modulePath -Force
    }

    $restart = New-TestPackage $testRoot 'restart' @() '[pscustomobject]@{ RebootRequired = $true; ExitCode = 3010; Message = ''Restart is required but is not initiated.'' }'
    Write-TestCatalog $catalogPath @($restart)
    $catalog = Import-PackageCatalog $catalogPath
    $run = Invoke-TestRunner (New-PackageInstallScript $catalog @('restart')) $testRoot
    Assert-True ($run.Result.success -and $run.Result.rebootRequired) 'Restart requirement propagates without rebooting'
    Assert-True ($run.Result.packages[0].exitCode -eq 3010) 'Windows package-reported exit codes survive the guest summary'

    $failure = New-TestPackage $testRoot 'failure' @() '$failure = [Exception]::new(''Deliberate offline test failure''); $failure.Data[''ExitCode''] = 1603; throw $failure'
    $afterFailure = New-TestPackage $testRoot 'after-failure' @('failure')
    Write-TestCatalog $catalogPath @($failure,$afterFailure)
    $catalog = Import-PackageCatalog $catalogPath
    $run = Invoke-TestRunner (New-PackageInstallScript $catalog @('after-failure')) $testRoot
    Assert-True ($run.ExitCode -ne 0 -and -not $run.Result.success) 'Guest failure produces nonzero exit and failure sentinel'
    Assert-True (($run.Result.packages.status -join ',') -eq 'failed,skipped') 'Subsequent packages are skipped after failure'
    Assert-True ($run.Result.packages[0].exitCode -eq 1603) 'Windows installer failures carry an explicit numeric code'

    $invalid = New-TestPackage $testRoot 'invalid' @() 'Write-Output ''missing result contract'''
    Write-TestCatalog $catalogPath @($invalid)
    $catalog = Import-PackageCatalog $catalogPath
    $run = Invoke-TestRunner (New-PackageInstallScript $catalog @('invalid')) $testRoot
    Assert-True (-not $run.Result.success) 'Invalid package result contracts fail the build'

    $largePackages = @(foreach ($index in 1..20) {
        New-TestPackage $testRoot ('package-' + $index.ToString('00') + ('x' * 22)) @() '[pscustomobject]@{ RebootRequired = $false; Message = (''Very long status message '' * 20) }'
    })
    Write-TestCatalog $catalogPath $largePackages
    $catalog = Import-PackageCatalog $catalogPath
    $run = Invoke-TestRunner (New-PackageInstallScript $catalog @($largePackages.id)) $testRoot
    Assert-True ($run.Result.packages.Count -eq 20 -and $run.Result.success) 'All 20 package statuses survive compact output limits'

    # A directory junction requires no symlink privilege on Windows.
    $linkedRoot = Join-Path $testRoot 'linked'
    $linkCreated = $false
    try { New-Item -ItemType Junction -Path $linkedRoot -Target $testRoot | Out-Null; $linkCreated = $true }
    catch { Write-Output 'SKIPPED: Junction test; this environment does not allow creating directory junctions.' }
    if ($linkCreated) {
        try { Assert-Throws { Import-PackageCatalog (Join-Path $linkedRoot 'catalog.json') } 'reparse-point' 'Linked catalog ancestry is rejected' }
        finally { (Get-Item -LiteralPath $linkedRoot -Force).Delete() }
    }

    Write-Output "Package tests passed: $script:passed assertions. No Windows features or MSI packages were installed."
}
finally {
    $resolvedTemp = [IO.Path]::GetFullPath($testRoot)
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedTemp.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedTemp).StartsWith('AsbPackages-')) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
