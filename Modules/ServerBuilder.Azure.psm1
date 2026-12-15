#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:requiredAzModules = @('Az.Accounts', 'Az.Resources', 'Az.Compute', 'Az.Network')
. (Join-Path $PSScriptRoot 'ServerBuilder.Estimates.ps1')
. (Join-Path $PSScriptRoot 'ServerBuilder.Reporting.ps1')
. (Join-Path $PSScriptRoot 'ServerBuilder.Disks.ps1')

function Get-BuilderTemplatePath {
    param([Parameter(Mandatory)]$Plan)
    $fileName = if ((Get-BuildOsType -Plan $Plan) -eq 'Linux') { 'linux-vm.json' } else { 'windows-vm.json' }
    Join-Path $PSScriptRoot "../Templates/$fileName"
}

function Get-BuilderGuestLogPath {
    param([ValidateSet('Windows','Linux')][string]$OsType = 'Windows')
    if ($OsType -eq 'Linux') { return '/var/log/azure-server-builder' }
    return 'C:\ProgramData\AzureServerBuilder'
}

function Get-BuilderValue {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
    } elseif ($null -ne $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $Default
}

function Get-BuilderMissingAzModule {
    [CmdletBinding()]
    param()
    foreach ($name in $script:requiredAzModules) {
        if (-not (Get-Module -Name $name -ListAvailable)) { $name }
    }
}

function Install-BuilderAzModule {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $missing = @(Get-BuilderMissingAzModule)
    if (-not $missing.Count) {
        Write-Information 'All required Azure PowerShell modules are available.' -InformationAction Continue
        return
    }
    if (-not $PSCmdlet.ShouldProcess(($missing -join ', '), 'Install from PSGallery for the current Windows user')) { return }

    $usePSResourceGet = Get-Command Install-PSResource -ErrorAction Ignore
    if (-not $usePSResourceGet -and -not (Get-Command Install-Module -ErrorAction Ignore)) {
        throw 'PowerShell needs Microsoft.PowerShell.PSResourceGet or PowerShellGet to install modules. Install a package manager and retry.'
    }
    foreach ($name in $missing) {
        Write-Information "Installing $name from PSGallery for the current user..." -InformationAction Continue
        $options = @{ Name = $name; Repository = 'PSGallery'; Scope = 'CurrentUser'; Confirm = $false; ErrorAction = 'Stop' }
        try {
            if ($usePSResourceGet) { Install-PSResource @options -TrustRepository -Quiet }
            else { Install-Module @options -Force -AllowClobber }
            if (-not (Get-Module -Name $name -ListAvailable)) { throw 'PowerShell cannot find the module on its module path after installation.' }
        } catch {
            throw "Could not install $name from PSGallery. $($_.Exception.Message) Run Install-Prerequisites.ps1 in PowerShell 7 to retry."
        }
    }
    Write-Information 'All required Azure PowerShell modules are available.' -InformationAction Continue
}

function Initialize-BuilderAzure {
    [CmdletBinding()]
    param()
    $missing = @(Get-BuilderMissingAzModule)
    if ($missing.Count) {
        throw "Missing Azure PowerShell modules: $($missing -join ', '). Select Connect to Azure or run Install-Prerequisites.ps1 in PowerShell 7."
    }
    foreach ($name in $script:requiredAzModules) {
        try { Import-Module $name -ErrorAction Stop }
        catch { throw "Could not load $name. $($_.Exception.Message)" }
    }
    Disable-AzContextAutosave -Scope Process | Out-Null
}

function Connect-BuilderAzure {
    [CmdletBinding()]
    param([switch]$UseDeviceAuthentication)
    Initialize-BuilderAzure
    # The WPF selectors own subscription selection. Disable console prompts and WAM's
    # parent-window requirement in this process only; browser/device authentication
    # remains interactive. Every deployment also checks the explicitly chosen context.
    Update-AzConfig -LoginExperienceV2 Off -EnableLoginByWam $false -EnableErrorRecordsPersistence $false -Scope Process -Confirm:$false -ErrorAction Stop | Out-Null
    $arguments = @{ Scope = 'Process'; SkipContextPopulation = $true; ErrorAction = 'Stop'; InformationAction = 'Continue' }
    if ($UseDeviceAuthentication) { $arguments.UseDeviceAuthentication = $true }
    Connect-AzAccount @arguments | Out-Null
    Get-AzSubscription -ErrorAction Stop | Where-Object State -eq 'Enabled' | ForEach-Object {
        [pscustomobject]@{
            Id = [string]$_.Id
            Name = [string]$_.Name
            TenantId = [string]$_.TenantId
            DisplayName = "$($_.Name) [$($_.Id)]"
        }
    } | Sort-Object Name
}

function Get-BuilderContext {
    [CmdletBinding()]
    param([Parameter(Mandatory)][guid]$SubscriptionId, [Parameter(Mandatory)][guid]$TenantId)
    Initialize-BuilderAzure
    Set-AzContext -SubscriptionId $SubscriptionId.ToString() -TenantId $TenantId.ToString() -Scope Process -ErrorAction Stop
}

function Get-BuilderLocations {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    Get-AzLocation -DefaultProfile $Context -ErrorAction Stop |
        Where-Object { @($_.Providers) -contains 'Microsoft.Compute' } |
        ForEach-Object { [pscustomobject]@{ Name = $_.Location; Location = $_.Location; DisplayName = $_.DisplayName } } |
        Sort-Object DisplayName
}

function Get-BuilderResourceGroups {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    Get-AzResourceGroup -DefaultProfile $Context -ErrorAction Stop |
        ForEach-Object { [pscustomobject]@{ Name = $_.ResourceGroupName; ResourceGroupName = $_.ResourceGroupName; DisplayName = $_.ResourceGroupName; Location = $_.Location } } |
        Sort-Object Name
}

function Get-BuilderSubnets {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Location, [Parameter(Mandatory)]$Context)
    $reserved = @('GatewaySubnet', 'AzureBastionSubnet', 'AzureFirewallSubnet', 'AzureFirewallManagementSubnet', 'RouteServerSubnet')
    foreach ($network in @(Get-AzVirtualNetwork -DefaultProfile $Context -ErrorAction Stop)) {
        if ($network.Location -ne $Location) { continue }
        foreach ($subnet in @($network.Subnets)) {
            if ($subnet.Name -in $reserved -or @(Get-BuilderValue $subnet 'Delegations' @()).Count -gt 0) { continue }
            [pscustomobject]@{
                Id = $subnet.Id
                Name = $subnet.Name
                DisplayName = "$($network.ResourceGroupName) / $($network.Name) / $($subnet.Name)"
            }
        }
    }
}

function Get-BuilderSkus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Location, [Parameter(Mandatory)]$Context)
    foreach ($sku in @(Get-AzComputeResourceSku -Location $Location -DefaultProfile $Context -ErrorAction Stop)) {
        if ($sku.ResourceType -ne 'virtualMachines' -or $Location -notin @($sku.Locations)) { continue }
        $capabilities = @{}
        foreach ($entry in @($sku.Capabilities)) { $capabilities[[string]$entry.Name] = [string]$entry.Value }
        if (-not $capabilities.ContainsKey('HyperVGenerations') -or ($capabilities.HyperVGenerations -split ',' | ForEach-Object Trim) -notcontains 'V2') { continue }
        if ($capabilities['TrustedLaunchDisabled'] -eq 'True') { continue }
        if ($capabilities['CpuArchitectureType'] -and $capabilities['CpuArchitectureType'] -ne 'x64') { continue }
        $blocked = $false
        foreach ($restriction in @(Get-BuilderValue $sku 'Restrictions' @())) {
            # The builder creates regional VMs; zone-only restrictions do not prohibit them.
            if ($restriction.Type -ne 'Location') { continue }
            $values = @(Get-BuilderValue $restriction 'Values' @())
            $info = Get-BuilderValue $restriction 'RestrictionInfo'
            $restrictedLocations = @($values) + @(Get-BuilderValue $info 'Locations' @())
            if ($restrictedLocations.Count -eq 0 -or $Location -in $restrictedLocations) { $blocked = $true }
        }
        if ($blocked) { continue }
        $cores = 0; $memory = 0.0
        [void][int]::TryParse($capabilities['vCPUs'], [ref]$cores)
        [void][double]::TryParse($capabilities['MemoryGB'], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$memory)
        [pscustomobject]@{
            Name = $sku.Name
            DisplayName = "$($sku.Name) | $cores vCPU | $memory GB"
            Cores = $cores
            Family = [string](Get-BuilderValue $sku 'Family')
            MemoryGB = $memory
            DiskControllers = [string]$capabilities['DiskControllerTypes']
            MaxDataDiskCount = [int]$capabilities['MaxDataDiskCount']
            PremiumIO = ($capabilities['PremiumIO'] -eq 'True')
        }
    }
}

function Assert-BuilderTarget {
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)]$Context)
    $errors = @(Test-BuildPlan -Plan $Plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    if ([string]$Context.Subscription.Id -ne [string]$Plan.SubscriptionId -or [string]$Context.Tenant.Id -ne [string]$Plan.TenantId) {
        throw 'The Azure context does not match the subscription and tenant in the build plan. Select the intended subscription again.'
    }
    $resourceGroup = Get-AzResourceGroup -Name $Plan.ResourceGroupName -DefaultProfile $Context -ErrorAction Stop
    if ($null -eq $resourceGroup) { throw 'The selected resource group no longer exists.' }
    $subnetMatch = [regex]::Match($Plan.SubnetId, '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.Network/virtualNetworks/([^/]+)/subnets/([^/]+)$', 'IgnoreCase')
    if (-not $subnetMatch.Success) { throw 'The subnet resource ID is invalid.' }
    $network = Get-AzVirtualNetwork -ResourceGroupName $subnetMatch.Groups[2].Value -Name $subnetMatch.Groups[3].Value -DefaultProfile $Context -ErrorAction Stop
    if ($network.Location -ne $Plan.Location) { throw 'The virtual network and VM must be in the same Azure region.' }
    $subnets = @($network.Subnets | Where-Object Id -eq $Plan.SubnetId)
    if ($subnets.Count -ne 1) { throw 'The selected subnet no longer exists in the virtual network.' }
    if ($subnets[0].Name -in @('GatewaySubnet','AzureBastionSubnet','AzureFirewallSubnet','AzureFirewallManagementSubnet','RouteServerSubnet') -or @(Get-BuilderValue $subnets[0] 'Delegations' @()).Count -gt 0) {
        throw 'Reserved and service-delegated subnets cannot be used for this VM.'
    }
    # Enumerating the RG propagates authorization errors instead of interpreting them as "not found".
    $resources = @(Get-AzResource -ResourceGroupName $Plan.ResourceGroupName -DefaultProfile $Context -ErrorAction Stop)
    $data = @(Get-BuilderValue $Plan 'DataDisks' @())
    $names = @(for ($i=0; $i -lt $data.Count; $i++) { "$($Plan.VmName)-data-$i" })
    $expected = @{
        'Microsoft.Compute/virtualMachines' = [string]$Plan.VmName
        'Microsoft.Network/networkInterfaces' = "$($Plan.VmName)-nic"
        'Microsoft.Network/networkSecurityGroups' = "$($Plan.VmName)-nsg"
        'Microsoft.Compute/disks' = @("$($Plan.VmName)-osdisk") + $names
    }
    foreach ($resource in $resources) {
        $type = [string]$resource.ResourceType
        if ($expected.ContainsKey($type) -and $resource.Name -in $expected[$type]) {
            throw "A resource named '$($resource.Name)' already exists. This builder only creates new servers; choose another VM name."
        }
    }
    $skus = @(Get-BuilderSkus -Location $Plan.Location -Context $Context | Where-Object Name -eq $Plan.VmSize)
    if ($skus.Count -ne 1) { throw 'The selected VM size is unavailable or incompatible with x64 Generation 2 Trusted Launch in this subscription and region.' }
    if ($skus[0].DiskControllers -match '^\s*NVMe\s*$' -and (Get-BuildOsType $Plan) -eq 'Windows' -and @($data | Where-Object { $_.Target }).Count) {
        throw 'Windows automatic formatting requires SCSI. Leave drive letters blank for attachment only or choose a SCSI size.'
    }
    if ($data.Count -gt $skus[0].MaxDataDiskCount) { throw "This SKU allows $($skus[0].MaxDataDiskCount) data disks or its limit is unavailable. Reduce the disk count or change size." }
    if (($Plan.OsDiskType -eq 'Premium_LRS' -or @($data | Where-Object Type -eq Premium_LRS).Count) -and -not $skus[0].PremiumIO) { throw 'This VM size does not support Premium SSD disks. Select Standard SSD or another size.' }
    $imageReference = Get-BuildImageReference -Plan $Plan
    $image = Get-AzVMImage -Location $Plan.Location -PublisherName $imageReference.Publisher -Offer $imageReference.Offer -Skus $imageReference.Sku -Version $imageReference.Version -DefaultProfile $Context -ErrorAction Stop
    if ($null -eq $image -or (Get-BuilderValue $image 'HyperVGeneration') -ne 'V2') { throw 'The chosen Generation 2 operating system image is not available in this region.' }
    $imageArchitecture = Get-BuilderValue $image 'Architecture'
    if ($imageArchitecture -and $imageArchitecture -ne 'x64') { throw 'The chosen operating system image must use the x64 architecture.' }
    $imageDisk = Get-BuilderValue $image 'OSDiskImage'
    $minimumDiskSize = Get-BuilderValue $imageDisk 'SizeInGb' 0
    if ([int]$Plan.OsDiskSizeGB -lt [int]$minimumDiskSize) { throw "The image needs an OS disk of at least $minimumDiskSize GB." }
    return $skus[0]
}

function Test-BuilderDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Plan,
        [AllowNull()][securestring]$AdminPassword,
        [Parameter(Mandatory)]$Context
    )
    $parameters = New-BuildParameters -Plan $Plan -AdminPassword $AdminPassword
    $sku = Assert-BuilderTarget -Plan $Plan -Context $Context
    $quota = Get-BuilderCpuQuota -Sku $sku -Location $Plan.Location -Context $Context
    if ($quota.Status -eq 'Insufficient') {
        throw "Insufficient vCPU quota in $($Plan.Location) for $($Plan.VmSize).`n$($quota.Summary)`nChoose a different size or region, or request a quota increase."
    }
    $arguments = @{
        ResourceGroupName = $Plan.ResourceGroupName
        TemplateFile = Get-BuilderTemplatePath -Plan $Plan
        TemplateParameterObject = $parameters
        Mode = 'Incremental'
        DefaultProfile = $Context
        ErrorAction = 'Stop'
    }
    $validation = @(Test-AzResourceGroupDeployment @arguments)
    if ($validation.Count -gt 0) {
        $messages = @($validation | ForEach-Object { [string](Get-BuilderValue $_ 'Message' 'Azure template validation failed.') })
        throw ($messages -join [Environment]::NewLine)
    }
    $whatIf = Get-AzResourceGroupDeploymentWhatIfResult @arguments -ResultFormat ResourceIdOnly
    $whatIfError = Get-BuilderValue $whatIf 'Error'
    if ($null -ne $whatIfError) { throw 'Azure could not produce a successful what-if result. Check permissions, policies and deployment validation in Azure.' }
    $changes = @(Get-BuilderValue $whatIf 'Changes' @() | ForEach-Object {
        [pscustomobject]@{ ChangeType = [string]$_.ChangeType; ResourceId = [string]$_.ResourceId }
    })
    if (@($changes | Where-Object ChangeType -in @('Delete','Modify')).Count) {
        throw 'Azure what-if reports changes to existing resources. This builder only creates new servers; choose another name and review the resource group.'
    }
    $resourcePrefix = "/subscriptions/$($Plan.SubscriptionId)/resourceGroups/$($Plan.ResourceGroupName)/providers/"
    $requiredCreates = @(
        $resourcePrefix + "Microsoft.Compute/virtualMachines/$($Plan.VmName)"
        $resourcePrefix + "Microsoft.Network/networkInterfaces/$($Plan.VmName)-nic"
        $resourcePrefix + "Microsoft.Network/networkSecurityGroups/$($Plan.VmName)-nsg"
    )
    foreach ($resourceId in $requiredCreates) {
        if (@($changes | Where-Object { $_.ResourceId -eq $resourceId -and $_.ChangeType -eq 'Create' }).Count -ne 1) {
            throw 'Azure what-if did not confirm creation of every planned VM, NIC and NSG. Resolve incomplete validation or existing resources before deploying.'
        }
    }
    $summary = ($changes | ForEach-Object { "$($_.ChangeType): $($_.ResourceId)" }) -join [Environment]::NewLine
    [pscustomobject]@{ Valid = $true; Summary = $summary; Changes = $changes; Quota = $quota }
}

function Read-BuilderPackageResult {
    param(
        [Parameter(Mandatory)]$RunCommandResult,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ExpectedIds,
        [ValidateSet('Windows','Linux')][string]$OsType = 'Windows',
        $Report
    )
    $guestLogPath = Get-BuilderGuestLogPath -OsType $OsType
    $messages = @((Get-BuilderValue $RunCommandResult 'Value' @()) | ForEach-Object { [string](Get-BuilderValue $_ 'Message' '') }) -join "`n"
    $markers = [regex]::Matches($messages, '(?m)^ASB_RESULT:([A-Za-z0-9+/=]+)\s*$')
    if ($markers.Count -ne 1) {
        throw "The VM exists, but application installation could not be verified. The guest result marker is missing or ambiguous. Inspect $guestLogPath on the VM; do not assume success."
    }
    try {
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($markers[0].Groups[1].Value))
        $result = ConvertFrom-Json -InputObject $json -ErrorAction Stop
    } catch { throw 'The VM exists, but its application installation result is invalid. Inspect the guest installation log.' }
    $packages = @(Get-BuilderValue $result 'packages' @())
    $verified = (Get-BuilderValue $result 'success') -is [bool] -and (Get-BuilderValue $result 'rebootRequired') -is [bool] -and $packages.Count -eq $ExpectedIds.Count
    for ($i = 0; $verified -and $i -lt $packages.Count; $i++) {
        $state = Get-BuilderValue $packages[$i] 'status'
        $verified = (Get-BuilderValue $packages[$i] 'id') -ceq $ExpectedIds[$i] -and $state -cin @('succeeded','failed','skipped') -and (-not $result.success -or $state -ceq 'succeeded')
    }
    if ($Report -and $verified) {
        $Report.RebootRequired = $result.rebootRequired
        for ($i = 0; $i -lt $packages.Count; $i++) {
            $Report.Packages[$i].Status = $packages[$i].status
            $code = Get-BuilderValue $packages[$i] 'exitCode'
            if (($code -is [int] -or $code -is [long]) -and $code -ge [int]::MinValue -and $code -le [int]::MaxValue) { $Report.Packages[$i].ExitCode = [int]$code }
        }
    }
    if ((Get-BuilderValue $result 'success') -isnot [bool] -or (Get-BuilderValue $result 'success') -ne $true) {
        throw "The VM was created, but one or more application packages failed. Inspect $guestLogPath on the VM. Existing Azure resources have been retained for diagnosis."
    }
    if ((Get-BuilderValue $result 'rebootRequired') -isnot [bool] -or $packages.Count -ne $ExpectedIds.Count) {
        throw 'The VM exists, but its application result is incomplete. Inspect the guest installation log.'
    }
    if (-not $verified) { throw 'The VM exists, but its application result does not confirm every requested package. Inspect the guest installation log.' }
    return $result
}

function Invoke-BuilderDeployment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]$Plan,
        [AllowNull()][securestring]$AdminPassword,
        $Context,
        [Parameter(Mandatory)]$Catalog,
        [scriptblock]$Log = { param($Message) Write-Verbose $Message },
        [string]$ReportDirectory = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AzureVMBuildKit/Reports'),
        $ReviewSnapshot,
        [scriptblock]$OnReportSaved
    )
    if (-not $PSCmdlet.ShouldProcess("$($Plan.SubscriptionId)/$($Plan.ResourceGroupName)/$($Plan.VmName)", 'Create an Azure VM, NIC, NSG and disks, format requested volumes and install selected packages')) { return }
    $report = New-BuilderReport $Plan $ReviewSnapshot
    $reportPath = $null
    try {
        if (-not $Context) {
            $report.Stage = 'Azure context selection'
            $Context = Get-BuilderContext -SubscriptionId $Plan.SubscriptionId -TenantId $Plan.TenantId
        }
        $result = Invoke-BuilderDeploymentSteps $Plan $AdminPassword $Context $Catalog $Log $report
        $report.Outcome = 'Succeeded'
        $report.Stage = 'Complete'
    } catch {
        if ($report.Stage -eq 'ARM deployment') { Set-BuilderArmEvidence $report $Plan $Context $null }
        if ($report.Infrastructure.VmState -eq 'Created' -or $report.ConfirmedResources.Count) { $report.Outcome = 'Partially completed' }
        throw
    } finally {
        # A disk error must not hide a deployment error or invite a repeat deployment.
        try {
            $reportPath = Save-BuilderReport $report $ReportDirectory
            if ($OnReportSaved) { & $OnReportSaved $reportPath | Out-Null }
            & $Log "As-built report saved to $reportPath" | Out-Null
        } catch { Write-Warning "Could not finish publishing the as-built report. Check the report directory: $ReportDirectory" -WarningAction Continue }
    }
    $result | Add-Member -NotePropertyName ReportPath -NotePropertyValue $reportPath -PassThru
}

function Invoke-BuilderDeploymentSteps($Plan, $AdminPassword, $Context, $Catalog, $Log, $Report) {
    $Report.Stage = 'Package validation'
    & $Log 'Checking the current Azure target and package hashes.' | Out-Null
    $osType = Get-BuildOsType -Plan $Plan
    $roles = @(Get-BuilderValue $Catalog 'Roles' @() | Where-Object { $_.id -eq $Plan.RoleId })
    if ($roles.Count -ne 1) { throw 'The selected server role is missing or ambiguous in this catalog.' }
    if ((Get-PackageOsType -Package $roles[0]) -ne $osType) { throw 'The selected server role is incompatible with the operating system in the build plan.' }
    # Prepare and hash-verify packages before any resource is created.
    $resolved = @(Resolve-BuildPackages -Catalog $Catalog -PackageIds @($Plan.PackageIds) -OsType $osType)
    $expectedPackageIds = @($resolved | ForEach-Object Id)
    $Report.Packages = @(foreach ($package in $resolved) {
        [ordered]@{ Id=Get-ReportText $package.id '^[a-z][a-z0-9-]{0,31}$'; CatalogVersion=Get-ReportText $package.version; Status='Not started'; ExitCode=$null }
    })
    $guestScript = New-PackageInstallScript -Catalog $Catalog -PackageIds @($Plan.PackageIds) -OsType $osType
    $Report.Stage = 'Azure preflight'
    $preflight = Test-BuilderDeployment -Plan $Plan -AdminPassword $AdminPassword -Context $Context
    & $Log $preflight.Quota.Summary | Out-Null
    $parameters = New-BuildParameters -Plan $Plan -AdminPassword $AdminPassword
    $Report.DataDisks = @(foreach ($item in $parameters.dataDisks) {
        [ordered]@{ Lun=$item.lun; Name=$item.name; SizeGiB=$item.diskSizeGB; Type=$item.managedDisk.storageAccountType
            Target=$Plan.DataDisks[$item.lun].Target; Status='Unverified' }
    })
    $targets = @($Report.DataDisks | Where-Object { $_.Target })
    if ($targets.Count) { $diskScript = New-BuilderDiskScript $targets $osType }
    $deploymentName = 'asb-{0}-{1}' -f $Plan.VmName, [guid]::NewGuid().ToString('N').Substring(0,12)
    & $Log "Creating VM '$($Plan.VmName)' in '$($Plan.Location)'. Deployment: $deploymentName" | Out-Null
    $Report.DeploymentId = "/subscriptions/$($Plan.SubscriptionId)/resourceGroups/$($Plan.ResourceGroupName)/providers/Microsoft.Resources/deployments/$deploymentName"
    $Report.Stage = 'ARM deployment'
    $Report.Infrastructure.VmState = 'Unverified'
    $deployment = New-AzResourceGroupDeployment -Name $deploymentName -ResourceGroupName $Plan.ResourceGroupName -TemplateFile (Get-BuilderTemplatePath -Plan $Plan) -TemplateParameterObject $parameters -Mode Incremental -DefaultProfile $Context -ErrorAction Stop
    if ($deployment.ProvisioningState -ne 'Succeeded') { throw "Azure deployment '$deploymentName' did not succeed. Inspect its deployment history; partial resources are retained." }
    Set-BuilderArmEvidence $Report $Plan $Context $deployment
    $packageResult = [pscustomobject]@{ success = $true; rebootRequired = $false; packages = @() }
    if ($targets.Count -or @($Plan.PackageIds).Count -gt 0) {
        $Report.Stage = 'Guest agent readiness'
        & $Log 'Waiting for the Azure VM agent before guest configuration.' | Out-Null
        $ready = $false
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            $view = Get-AzVM -ResourceGroupName $Plan.ResourceGroupName -Name $Plan.VmName -Status -DefaultProfile $Context -ErrorAction Stop
            $agent = Get-BuilderValue $view 'VMAgent'
            $states = @(Get-BuilderValue $agent 'Statuses' @())
            if (@($states | Where-Object Code -eq 'ProvisioningState/succeeded').Count) { $ready = $true; break }
            Start-Sleep -Seconds 10
        }
        if (-not $ready) { throw 'The VM was created but its guest agent was not ready after five minutes. Packages were not installed; inspect VM agent health and outbound connectivity.' }
        $commandId = if ($osType -eq 'Linux') { 'RunShellScript' } else { 'RunPowerShellScript' }
    }
    if ($targets.Count) {
        $Report.Stage = 'Data disk setup'
        & $Log 'Verifying new disk attachments and configuring selected volumes.' | Out-Null
        Invoke-BuilderDiskSetup $Plan $Context $targets $commandId $diskScript
    }
    if (@($Plan.PackageIds).Count) {
        $guestLogPath = Get-BuilderGuestLogPath -OsType $osType
        & $Log "Installing selected application packages. Guest logs are in $guestLogPath." | Out-Null
        $Report.Stage = 'Application installation'
        foreach ($entry in $Report.Packages) { $entry.Status = 'Unverified' }
        $runResult = Invoke-AzVMRunCommand -ResourceGroupName $Plan.ResourceGroupName -VMName $Plan.VmName -CommandId $commandId -ScriptString $guestScript -DefaultProfile $Context -ErrorAction Stop
        $packageResult = Read-BuilderPackageResult -RunCommandResult $runResult -ExpectedIds $expectedPackageIds -OsType $osType -Report $Report
    }
    & $Log 'VM deployment and selected package installation completed.' | Out-Null
    [pscustomobject]@{
        DeploymentName = $deploymentName
        VmName = $Plan.VmName
        ResourceGroupName = $Plan.ResourceGroupName
        ProvisioningState = $deployment.ProvisioningState
        PackageResult = $packageResult
        RebootRequired = [bool](Get-BuilderValue $packageResult 'rebootRequired' $false)
    }
}

Export-ModuleMember -Function Get-BuilderMissingAzModule, Install-BuilderAzModule, Initialize-BuilderAzure, Connect-BuilderAzure, Get-BuilderContext, Get-BuilderLocations, Get-BuilderResourceGroups, Get-BuilderSubnets, Get-BuilderSkus, Get-BuilderRetailEstimate, Get-BuilderCpuQuota, Test-BuilderDeployment, Invoke-BuilderDeployment
