#requires -Version 7.2
[CmdletBinding()]
param(
    [string]$CatalogPath = (Join-Path $PSScriptRoot 'Catalog\catalog.json'),
    [switch]$Demo,
    [switch]$SmokeTest,
    [string]$ScreenshotPath
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'The desktop GUI requires Windows and PowerShell 7.2 or later.' }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Start the GUI with: pwsh -STA -File .\Start-AzureServerBuilder.ps1'
}
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
foreach ($module in 'Core','Packages','Azure') {
    Import-Module (Join-Path $PSScriptRoot "Modules\ServerBuilder.$module.psm1") -Force
}
$script:root = $PSScriptRoot
$script:demoMode = [bool]$Demo
$script:loading = $true
$script:worker = $null
$script:previewJson = $null
$script:additionalTags = @{}
$script:createdUtc = [DateTime]::UtcNow.ToString('o')
$script:catalog = Import-PackageCatalog -CatalogPath $CatalogPath
$script:packageChecks = @{}
$script:logQueue = [Collections.Concurrent.ConcurrentQueue[string]]::new()
$xmlReader = [Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'UI\MainWindow.xaml'))
try { $script:window = [Windows.Markup.XamlReader]::Load($xmlReader) } finally { $xmlReader.Dispose() }
$script:ui = @{}
foreach ($name in @('ModeText','ConnectButton','DeviceLogin','ConnectionText','MainTabs','SubscriptionBox','LocationBox',
    'ResourceGroupBox','SizeBox','SubnetBox','VmNameBox','ImageBox','AdminBox','PasswordInput','DiskTypeBox','DiskSizeBox',
    'EnvironmentBox','OwnerBox','CatalogButton','CatalogText','RoleBox','RoleDescription','PackagePanel','ReviewButton',
    'PreviewButton','ReviewText','ImportButton','ExportButton','DeployButton','LogText','StatusText','BusyBar')) {
    $script:ui[$name] = $script:window.FindName($name)
    if (-not $script:ui[$name]) { throw "Missing UI control: $name" }
}

function Add-Activity([string]$Message) {
    $script:ui.LogText.AppendText(('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) + [Environment]::NewLine)
    $script:ui.LogText.ScrollToEnd()
}
function Update-Buttons {
    $busy = $null -ne $script:worker
    foreach ($name in 'ConnectButton','CatalogButton','ReviewButton','ImportButton','ExportButton',
        'SubscriptionBox','ResourceGroupBox','LocationBox','SizeBox','SubnetBox','RoleBox','PackagePanel',
        'VmNameBox','ImageBox','AdminBox','PasswordInput','DiskTypeBox','DiskSizeBox','EnvironmentBox','OwnerBox','DeviceLogin') {
        $script:ui[$name].IsEnabled = -not $busy
    }
    $script:ui.ConnectButton.IsEnabled = -not $busy -and -not $script:demoMode
    $script:ui.PreviewButton.IsEnabled = -not $busy -and -not $script:demoMode -and $null -ne $script:ui.SubscriptionBox.SelectedItem
    $script:ui.DeployButton.IsEnabled = -not $busy -and -not $script:demoMode -and $null -ne $script:previewJson
    $script:ui.BusyBar.Visibility = if ($busy) { 'Visible' } else { 'Collapsed' }
}
function Clear-Preview {
    $script:previewJson = $null
    Update-Buttons
}
function Show-Failure($ErrorObject) {
    $message = if ($ErrorObject.Exception) { $ErrorObject.Exception.Message } else { [string]$ErrorObject }
    Add-Activity "ERROR: $message"
    $script:ui.StatusText.Text = 'Action failed. See Activity for details.'
    [void][Windows.MessageBox]::Show($script:window, $message, 'Azure Server Builder', 'OK', 'Error')
}
function Start-BuilderTask([string]$Label, [scriptblock]$Work, [hashtable]$Data, [scriptblock]$Done) {
    if ($script:worker) { throw 'Wait for the current operation to complete.' }
    $Data.LogQueue = $script:logQueue
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($Root, $Task, $Data)
        $ErrorActionPreference = 'Stop'
        foreach ($module in 'Core','Packages','Azure') {
            Import-Module (Join-Path $Root "Modules\ServerBuilder.$module.psm1") -Force
        }
        & ([scriptblock]::Create($Task)) $Data
    }).AddArgument($script:root).AddArgument($Work.ToString()).AddArgument($Data)
    try {
        $script:worker = @{ PowerShell=$ps; Handle=$ps.BeginInvoke(); Done=$Done; Label=$Label; Started=Get-Date; Data=$Data }
    } catch { $ps.Dispose(); throw }
    $script:ui.StatusText.Text = $Label
    Add-Activity $Label
    Update-Buttons
}
$script:timer = [Windows.Threading.DispatcherTimer]::new()
$script:timer.Interval = [TimeSpan]::FromMilliseconds(250)
$script:timer.Add_Tick({
    $message = ''
    while ($script:logQueue.TryDequeue([ref]$message)) { Add-Activity $message }
    if (-not $script:worker) { return }
    $elapsed = [int]((Get-Date) - $script:worker.Started).TotalSeconds
    $script:ui.StatusText.Text = "$($script:worker.Label) ($elapsed seconds)"
    # Device authentication instructions are emitted on Az's information/warning streams.
    foreach ($streamName in 'Information','Warning') {
        $stream = $script:worker.PowerShell.Streams.$streamName
        while ($stream.Count -gt 0) {
            Add-Activity ([string]$stream[0])
            $stream.RemoveAt(0)
        }
    }
    if (-not $script:worker.Handle.IsCompleted) { return }
    $finished = $script:worker
    $script:worker = $null
    Update-Buttons
    try {
        $result = @($finished.PowerShell.EndInvoke($finished.Handle))
        if ($finished.PowerShell.HadErrors) { throw ($finished.PowerShell.Streams.Error | Out-String) }
        $script:ui.StatusText.Text = 'Ready'
        & $finished.Done ($result | Select-Object -Last 1)
    } catch { Clear-Preview; Show-Failure $_ }
    finally {
        if ($finished.Data.AdminPassword) { $finished.Data.AdminPassword.Dispose(); $finished.Data.Remove('AdminPassword') }
        $finished.PowerShell.Dispose()
    }
})

function Set-Items([string]$Control, $Items, [string]$Property = '', [string]$Value = '') {
    $script:ui[$Control].ItemsSource = @($Items)
    $script:ui[$Control].SelectedIndex = -1
    if ($Value) {
        foreach ($item in $script:ui[$Control].Items) {
            $candidate = if ($Property) { $item.$Property } else { [string]$item }
            if ($candidate -eq $Value) { $script:ui[$Control].SelectedItem = $item; break }
        }
    } elseif ($script:ui[$Control].Items.Count -gt 0) { $script:ui[$Control].SelectedIndex = 0 }
}
function Update-PackageSelection {
    $role = $script:ui.RoleBox.SelectedItem
    if (-not $role) { return }
    $script:ui.RoleDescription.Text = $role.description
    foreach ($id in $script:packageChecks.Keys) { $script:packageChecks[$id].IsChecked = $id -in @($role.packageIds) }
    Clear-Preview
}
function Show-Catalogue {
    $script:ui.CatalogText.Text = $script:catalog.CatalogPath
    $script:ui.PackagePanel.Children.Clear()
    $script:packageChecks = @{}
    foreach ($package in $script:catalog.Packages) {
        $check = [Windows.Controls.CheckBox]::new()
        $check.Margin = '0,0,0,15'
        $check.IsEnabled = [bool]$package.enabled
        $stack = [Windows.Controls.StackPanel]::new()
        $title = [Windows.Controls.TextBlock]::new()
        $title.Text = "$($package.name)  |  $($package.version)"
        $title.FontWeight = 'SemiBold'
        $description = [Windows.Controls.TextBlock]::new()
        $description.Text = $package.description
        $description.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#64748B')
        $description.TextWrapping = 'Wrap'
        $description.MaxWidth = 690
        $description.Margin = '0,4,0,0'
        [void]$stack.Children.Add($title)
        [void]$stack.Children.Add($description)
        $check.Content = $stack
        $check.Add_Checked({ Clear-Preview })
        $check.Add_Unchecked({ Clear-Preview })
        $script:packageChecks[$package.id] = $check
        [void]$script:ui.PackagePanel.Children.Add($check)
    }
    Set-Items 'RoleBox' $script:catalog.Roles
    Update-PackageSelection
}
function Get-UiPlan {
    $sub = $script:ui.SubscriptionBox.SelectedItem
    $location = $script:ui.LocationBox.SelectedItem
    $size = $script:ui.SizeBox.SelectedItem
    $subnet = $script:ui.SubnetBox.SelectedItem
    $group = $script:ui.ResourceGroupBox.SelectedItem
    $role = $script:ui.RoleBox.SelectedItem
    if (-not ($sub -and $location -and $size -and $subnet -and $group -and $role)) {
        throw 'Select a subscription, resource group, region, size, subnet and server function first.'
    }
    $diskSize = 0
    if (-not [int]::TryParse($script:ui.DiskSizeBox.Text, [ref]$diskSize)) { throw 'OS disk size must be a whole number of GiB.' }
    $selected = @($script:packageChecks.Keys | Where-Object { $script:packageChecks[$_].IsChecked } | Sort-Object)
    $resolved = @(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $selected)
    $tags = [ordered]@{}
    foreach ($key in @($script:additionalTags.Keys | Sort-Object)) { $tags[$key] = $script:additionalTags[$key] }
    $tags.Environment = $script:ui.EnvironmentBox.Text.Trim()
    $tags.Owner = $script:ui.OwnerBox.Text.Trim()
    $plan = [ordered]@{
        SchemaVersion=1; SubscriptionId=[string]$sub.Id; TenantId=[string]$sub.TenantId
        ResourceGroupName=[string]$group.ResourceGroupName; Location=[string]$location.Location
        VmName=$script:ui.VmNameBox.Text.Trim(); VmSize=[string]$size.Name
        ImageSku=[string]$script:ui.ImageBox.SelectedItem; AdminUsername=$script:ui.AdminBox.Text.Trim()
        SubnetId=[string]$subnet.Id; OsDiskType=[string]$script:ui.DiskTypeBox.SelectedItem; OsDiskSizeGB=$diskSize
        RoleId=[string]$role.id; PackageIds=@($resolved | ForEach-Object { $_.id })
        Tags=$tags
        CreatedUtc=$script:createdUtc
    }
    $errors = @(Test-BuildPlan -Plan $plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    return $plan
}
function Get-PreviewPassword {
    $password = $script:ui.PasswordInput.SecurePassword.Copy()
    if ($password.Length -lt 12) { $password.Dispose(); throw 'Enter an administrator password of at least 12 characters. Azure also checks complexity.' }
    return $password
}
function Get-PlanReview($Plan) {
    $packages = @(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $Plan.PackageIds)
    $inventory = if ($packages.Count) { ($packages | ForEach-Object { "  $($_.name) $($_.version) [$($_.id)]" }) -join "`n" } else { '  No application packages selected.' }
    return "BUILD PLAN`n$($Plan.VmName) | $($Plan.Location) | $($Plan.VmSize)`n`nAPPLICATION ORDER`n$inventory`n`nCONFIGURATION (no credentials)`n$($Plan | ConvertTo-Json -Depth 12)"
}
function Get-RegionData {
    if ($script:loading -or $script:demoMode) { return }
    Clear-Preview
    $sub = $script:ui.SubscriptionBox.SelectedItem
    $location = $script:ui.LocationBox.SelectedItem
    if (-not ($sub -and $location)) { return }
    $script:loading = $true
    Set-Items 'SizeBox' @()
    Set-Items 'SubnetBox' @()
    $script:loading = $false
    Start-BuilderTask 'Loading regional sizes and subnets' {
        param($Data)
        $context = Get-BuilderContext -SubscriptionId $Data.SubscriptionId -TenantId $Data.TenantId
        [pscustomobject]@{
            Sizes=@(Get-BuilderSkus -Location $Data.Location -Context $context)
            Subnets=@(Get-BuilderSubnets -Location $Data.Location -Context $context)
        }
    } @{ SubscriptionId=$sub.Id; TenantId=$sub.TenantId; Location=$location.Location } {
        param($Result)
        $script:loading = $true
        Set-Items 'SizeBox' $Result.Sizes
        Set-Items 'SubnetBox' $Result.Subnets
        $script:loading = $false
        Add-Activity "Loaded $(@($Result.Sizes).Count) compatible sizes and $(@($Result.Subnets).Count) subnets."
    }
}
$script:ui.ConnectButton.Add_Click({
    try {
        Clear-Preview
        $script:ui.MainTabs.SelectedIndex = 3
        Start-BuilderTask 'Signing in to Azure; follow the login prompt or Activity instructions' {
            param($Data)
            [pscustomobject]@{ Subscriptions=@(Connect-BuilderAzure -UseDeviceAuthentication:$Data.DeviceLogin) }
        } @{ DeviceLogin=[bool]$script:ui.DeviceLogin.IsChecked } {
            param($Result)
            $script:ui.ConnectionText.Text = 'Connected. Select a subscription and region to load current Azure inventory.'
            Set-Items 'SubscriptionBox' $Result.Subscriptions
            $script:ui.MainTabs.SelectedIndex = 0
        }
    } catch { Show-Failure $_ }
})
$script:ui.SubscriptionBox.Add_SelectionChanged({
    if ($script:loading -or $script:demoMode) { return }
    try {
        Clear-Preview
        $sub = $script:ui.SubscriptionBox.SelectedItem
        $script:loading = $true
        foreach ($name in 'LocationBox','ResourceGroupBox','SizeBox','SubnetBox') { Set-Items $name @() }
        $script:loading = $false
        if (-not $sub) { return }
        Start-BuilderTask 'Loading subscription inventory' {
            param($Data)
            $context = Get-BuilderContext -SubscriptionId $Data.SubscriptionId -TenantId $Data.TenantId
            [pscustomobject]@{ Locations=@(Get-BuilderLocations -Context $context); Groups=@(Get-BuilderResourceGroups -Context $context) }
        } @{ SubscriptionId=$sub.Id; TenantId=$sub.TenantId } {
            param($Result)
            $script:loading = $true
            Set-Items 'ResourceGroupBox' $Result.Groups
            Set-Items 'LocationBox' $Result.Locations
            $script:loading = $false
            Get-RegionData
        }
    } catch { $script:loading = $false; Show-Failure $_ }
})
$script:ui.LocationBox.Add_SelectionChanged({ try { Get-RegionData } catch { Show-Failure $_ } })
$script:ui.RoleBox.Add_SelectionChanged({ if (-not $script:loading) { Update-PackageSelection } })
$script:ui.CatalogButton.Add_Click({
    try {
        $dialog = [Microsoft.Win32.OpenFileDialog]::new()
        $dialog.Filter = 'Package catalogue (*.json)|*.json'
        if ($dialog.ShowDialog($script:window)) {
            $newCatalog = Import-PackageCatalog -CatalogPath $dialog.FileName
            $script:catalog = $newCatalog
            Show-Catalogue
            Clear-Preview
            Add-Activity "Loaded catalogue: $($newCatalog.CatalogPath)"
        }
    } catch { Show-Failure $_ }
})
$script:ui.ReviewButton.Add_Click({
    try { $script:ui.ReviewText.Text = Get-PlanReview (Get-UiPlan) } catch { Show-Failure $_ }
})
$script:ui.ExportButton.Add_Click({
    try {
        $plan = Get-UiPlan
        $dialog = [Microsoft.Win32.SaveFileDialog]::new()
        $dialog.Filter = 'Build plan (*.json)|*.json'
        $dialog.FileName = "$($plan.VmName).json"
        if ($dialog.ShowDialog($script:window)) {
            Export-BuildPlan -Plan $plan -Path $dialog.FileName
            Add-Activity "Exported credential-free plan: $($dialog.FileName)"
        }
    } catch { Show-Failure $_ }
})
function Apply-ImportedPlan($Plan, $Inventory) {
    $script:loading = $true
    try {
        Set-Items 'LocationBox' $script:ui.LocationBox.ItemsSource 'Location' $Plan.Location
        Set-Items 'ResourceGroupBox' $script:ui.ResourceGroupBox.ItemsSource 'ResourceGroupName' $Plan.ResourceGroupName
        Set-Items 'SizeBox' $Inventory.Sizes 'Name' $Plan.VmSize
        Set-Items 'SubnetBox' $Inventory.Subnets 'Id' $Plan.SubnetId
        Set-Items 'RoleBox' $script:catalog.Roles 'id' $Plan.RoleId
        $script:ui.VmNameBox.Text = $Plan.VmName
        $script:ui.AdminBox.Text = $Plan.AdminUsername
        $script:ui.ImageBox.SelectedItem = $Plan.ImageSku
        $script:ui.DiskTypeBox.SelectedItem = $Plan.OsDiskType
        $script:ui.DiskSizeBox.Text = [string]$Plan.OsDiskSizeGB
        $script:ui.EnvironmentBox.Text = $Plan.Tags.Environment
        $script:ui.OwnerBox.Text = $Plan.Tags.Owner
        $script:additionalTags = @{}
        foreach ($key in $Plan.Tags.Keys) {
            if ($key -notin @('Environment','Owner')) { $script:additionalTags[$key] = $Plan.Tags[$key] }
        }
        $script:ui.PasswordInput.Clear()
        $script:createdUtc = $Plan.CreatedUtc
        foreach ($id in $script:packageChecks.Keys) { $script:packageChecks[$id].IsChecked = $id -in $Plan.PackageIds }
        $script:ui.RoleDescription.Text = $script:ui.RoleBox.SelectedItem.description
        $script:ui.ReviewText.Text = Get-PlanReview (Get-UiPlan)
        Add-Activity 'Imported build plan. Re-enter the password and run Azure preview.'
    } finally { $script:loading = $false; Clear-Preview }
}
$script:ui.ImportButton.Add_Click({
    try {
        $dialog = [Microsoft.Win32.OpenFileDialog]::new()
        $dialog.Filter = 'Build plan (*.json)|*.json'
        if (-not $dialog.ShowDialog($script:window)) { return }
        $plan = Import-BuildPlan -Path $dialog.FileName
        $sub = $script:ui.SubscriptionBox.SelectedItem
        if (-not $sub -or $sub.Id -ne $plan.SubscriptionId -or $sub.TenantId -ne $plan.TenantId) {
            throw 'Connect and select the subscription and tenant specified in this plan before importing.'
        }
        [void]@(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $plan.PackageIds)
        if (-not @($script:catalog.Roles | Where-Object id -eq $plan.RoleId).Count) { throw 'The plan server function is not in the selected catalogue.' }
        if ($script:demoMode) {
            Apply-ImportedPlan $plan @{ Sizes=$script:ui.SizeBox.ItemsSource; Subnets=$script:ui.SubnetBox.ItemsSource }
        } else {
            Clear-Preview
            Start-BuilderTask 'Loading inventory for imported plan' {
                param($Data)
                $context = Get-BuilderContext -SubscriptionId $Data.Plan.SubscriptionId -TenantId $Data.Plan.TenantId
                [pscustomobject]@{ Plan=$Data.Plan; Sizes=@(Get-BuilderSkus -Location $Data.Plan.Location -Context $context); Subnets=@(Get-BuilderSubnets -Location $Data.Plan.Location -Context $context) }
            } @{ Plan=$plan } { param($Result); Apply-ImportedPlan $Result.Plan $Result }
        }
    } catch { Show-Failure $_ }
})
$script:ui.PreviewButton.Add_Click({
    try {
        Clear-Preview
        $plan = Get-UiPlan
        $password = Get-PreviewPassword
        $script:ui.ReviewText.Text = Get-PlanReview $plan
        Start-BuilderTask 'Validating deployment and requesting Azure What-If' {
            param($Data)
            $context = Get-BuilderContext -SubscriptionId $Data.Plan.SubscriptionId -TenantId $Data.Plan.TenantId
            $preview = Test-BuilderDeployment -Plan $Data.Plan -AdminPassword $Data.AdminPassword -Context $context
            [pscustomobject]@{ Plan=$Data.Plan; Preview=$preview }
        } @{ Plan=$plan; AdminPassword=$password } {
            param($Result)
            if (-not $Result.Preview.Valid) { throw 'Azure validation did not pass.' }
            $script:previewJson = $Result.Plan | ConvertTo-Json -Depth 12 -Compress
            $script:ui.ReviewText.Text = (Get-PlanReview $Result.Plan) + "`n`nAZURE WHAT-IF`n" + $Result.Preview.Summary
            Add-Activity 'Azure validation and preview completed. The reviewed build can now be deployed.'
            Update-Buttons
        }
    } catch { Show-Failure $_ }
})
$script:ui.DeployButton.Add_Click({
    try {
        $plan = Get-UiPlan
        if ($script:demoMode -or -not $script:previewJson -or ($plan | ConvertTo-Json -Depth 12 -Compress) -cne $script:previewJson) {
            Clear-Preview
            throw 'The build has changed or has not passed preview. Run Validate + Azure preview again.'
        }
        $answer = [Windows.MessageBox]::Show($script:window,
            "Create $($plan.VmName) in $($plan.ResourceGroupName), $($plan.Location), subscription $($plan.SubscriptionId)?`n`nThis creates billable resources and executes the reviewed application packages.",
            'Deploy reviewed build', 'YesNo', 'Question', 'No')
        if ($answer -ne 'Yes') { return }
        $password = Get-PreviewPassword
        Clear-Preview
        $script:ui.MainTabs.SelectedIndex = 3
        Start-BuilderTask 'Deploying server and applications; keep this window open' {
            param($Data)
            $context = Get-BuilderContext -SubscriptionId $Data.Plan.SubscriptionId -TenantId $Data.Plan.TenantId
            $logger = { param($Message); $Data.LogQueue.Enqueue([string]$Message) }
            Invoke-BuilderDeployment -Plan $Data.Plan -AdminPassword $Data.AdminPassword -Context $context -Catalog $Data.Catalog -Log $logger -Confirm:$false
        } @{ Plan=$plan; AdminPassword=$password; Catalog=$script:catalog } {
            param($Result)
            $script:ui.PasswordInput.Clear()
            Add-Activity ($Result | ConvertTo-Json -Depth 12)
            $script:ui.StatusText.Text = if ($Result.RebootRequired) { 'Build completed. A controlled reboot is required.' } else { 'Build completed successfully.' }
        }
    } catch { Show-Failure $_ }
})
foreach ($name in 'VmNameBox','AdminBox','DiskSizeBox','EnvironmentBox','OwnerBox') {
    $script:ui[$name].Add_TextChanged({ Clear-Preview })
}
foreach ($name in 'ResourceGroupBox','SizeBox','SubnetBox','ImageBox','DiskTypeBox') {
    $script:ui[$name].Add_SelectionChanged({ Clear-Preview })
}
$script:ui.PasswordInput.Add_PasswordChanged({ Clear-Preview })
$script:window.Add_Closing({
    param($Sender, $EventArgs)
    if ($script:worker) {
        $EventArgs.Cancel = $true
        [void][Windows.MessageBox]::Show($script:window, 'An operation is still running. Wait for it to finish before closing; closing cannot cancel an Azure deployment.', 'Operation in progress', 'OK', 'Information')
    }
})

Set-Items 'ImageBox' @('2022-datacenter-g2','2025-datacenter-g2')
Set-Items 'DiskTypeBox' @('StandardSSD_LRS','Premium_LRS')
Show-Catalogue
if ($Demo) {
    $subscriptionId = '11111111-1111-4111-8111-111111111111'
    Set-Items 'SubscriptionBox' @([pscustomobject]@{ Name='Demo subscription (offline)'; Id=$subscriptionId; TenantId='22222222-2222-4222-8222-222222222222' })
    Set-Items 'ResourceGroupBox' @([pscustomobject]@{ ResourceGroupName='rg-server-builds-demo' })
    Set-Items 'LocationBox' @([pscustomobject]@{ Location='australiaeast'; DisplayName='Australia East (demo)' })
    Set-Items 'SizeBox' @([pscustomobject]@{ Name='Standard_D2s_v5'; DisplayName='Standard_D2s_v5 | 2 vCPU | 8 GiB (demo)'; Cores=2; MemoryGB=8; PremiumIO=$true })
    Set-Items 'SubnetBox' @([pscustomobject]@{ Id="/subscriptions/$subscriptionId/resourceGroups/rg-network-demo/providers/Microsoft.Network/virtualNetworks/vnet-demo/subnets/servers"; DisplayName='vnet-demo / servers (demo)' })
    $script:ui.OwnerBox.Text = 'Infrastructure team'
    $script:ui.ModeText.Text = 'OFFLINE DEMO'
    $script:ui.ConnectionText.Text = 'OFFLINE DEMO — sample inventory only. Azure login, preview and deployment are disabled.'
}
$script:loading = $false
Update-Buttons
Add-Activity 'Builder ready. No Azure resources have been created.'
if ($SmokeTest) {
    if (-not $Demo) { throw 'Use -Demo with -SmokeTest to verify without Azure.' }
    $plan = Get-UiPlan
    $script:ui.ReviewText.Text = Get-PlanReview $plan
    # Exercise actual role selection events and verify dependencies reach the plan.
    foreach ($role in $script:catalog.Roles) {
        $script:ui.RoleBox.SelectedItem = $role
        $rolePlan = Get-UiPlan
        foreach ($packageId in $role.packageIds) {
            if ($packageId -notin $rolePlan.PackageIds) { throw "Role selection did not include $packageId." }
        }
    }
    $script:ui.RoleBox.SelectedIndex = 0
    # A changed field must invalidate the previous Azure preview.
    $script:previewJson = 'previous-preview'
    $script:ui.VmNameBox.Text = 'srv-test-02'
    if ($null -ne $script:previewJson) { throw 'Configuration changes must invalidate preview.' }
    $script:ui.VmNameBox.Text = 'srv-app-01'
    $roundTrip = Get-UiPlan
    $roundTrip.Tags['CostCenter'] = 'IT-100'
    Apply-ImportedPlan $roundTrip @{ Sizes=$script:ui.SizeBox.ItemsSource; Subnets=$script:ui.SubnetBox.ItemsSource }
    if ((Get-UiPlan).VmName -ne $roundTrip.VmName) { throw 'Plan import did not restore the server name.' }
    if ((Get-UiPlan).Tags.CostCenter -ne 'IT-100') { throw 'Plan import must preserve additional tags.' }
    if ($script:ui.DeployButton.IsEnabled -or $script:ui.PreviewButton.IsEnabled) { throw 'Demo must never enable live Azure operations.' }
    # Exercise the same asynchronous runspace and dispatcher path used by Azure tasks.
    $script:smokeWorkerValue = $null
    Start-BuilderTask 'Checking asynchronous GUI worker' {
        param($Data)
        $Data.LogQueue.Enqueue('Offline background worker completed.')
        [pscustomobject]@{ Value = $Data.Value }
    } @{ Value = 'worker-ok' } { param($Result); $script:smokeWorkerValue = $Result.Value }
    $script:timer.Start()
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while ($script:worker -and [DateTime]::UtcNow -lt $deadline) {
        $frame = [Windows.Threading.DispatcherFrame]::new()
        [void]$script:window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{ $frame.Continue = $false })
        [Windows.Threading.Dispatcher]::PushFrame($frame)
        Start-Sleep -Milliseconds 25
    }
    $script:timer.Stop()
    if ($script:worker -or $script:smokeWorkerValue -ne 'worker-ok') { throw 'Asynchronous GUI worker did not complete correctly.' }
    $script:window.Show()
    $script:window.UpdateLayout()
    if ($ScreenshotPath) {
        $target = [IO.Path]::GetFullPath($ScreenshotPath)
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target)) | Out-Null
        $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new([int]$script:window.ActualWidth, [int]$script:window.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
        $bitmap.Render($script:window)
        $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
        $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $file = [IO.File]::Create($target)
        try { $encoder.Save($file) } finally { $file.Dispose() }
    }
    $script:window.Close()
    Write-Output 'PASS: WPF controls, demo plan, roles, import, preview invalidation, deployment guard and asynchronous worker.'
} else {
    $script:timer.Start()
    try { [void]$script:window.ShowDialog() } finally { $script:timer.Stop() }
}
