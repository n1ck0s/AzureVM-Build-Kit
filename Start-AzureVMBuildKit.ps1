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
    throw 'Start the GUI with: pwsh -STA -File .\Start-AzureVMBuildKit.ps1'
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
$script:reviewSnapshot = $null
$script:lastReport = $null
$script:additionalTags = @{}
$script:createdUtc = [DateTime]::UtcNow.ToString('o')
$script:catalog = Import-PackageCatalog -CatalogPath $CatalogPath
$script:packageChecks = @{}
$script:logQueue = [Collections.Concurrent.ConcurrentQueue[string]]::new()
$xmlReader = [Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'UI\MainWindow.xaml'))
try { $script:window = [Windows.Markup.XamlReader]::Load($xmlReader) } finally { $xmlReader.Dispose() }
$script:ui = @{}
foreach ($name in @('ModeText','ConnectButton','DeviceLogin','ConnectionText','MainTabs','SubscriptionBox','LocationBox',
    'ResourceGroupBox','SizeBox','SubnetBox','VmNameBox','OperatingSystemBox','ImageBox','AdminBox','PasswordInput','DiskTypeBox','DiskSizeBox',
    'PasswordPanel','SshPanel','SshKeyInput','LoadSshKeyButton','DiskSizeLabel',
    'AddDiskButton','DiskRows','DiskHelp','DiskTargetLabel',
    'EnvironmentBox','OwnerBox','CatalogButton','CatalogText','RoleBox','RoleDescription','PackagePanel','ReviewButton',
    'PreviewButton','EstimateButton','EstimateText','ReviewText','ImportButton','ExportButton','DeployButton','OpenReportButton','LogText','StatusText','BusyBar')) {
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
        'VmNameBox','OperatingSystemBox','ImageBox','AdminBox','PasswordInput','SshKeyInput','LoadSshKeyButton',
        'DiskTypeBox','DiskSizeBox','EnvironmentBox','OwnerBox','DeviceLogin') {
        $script:ui[$name].IsEnabled = -not $busy
    }
    $script:ui.ConnectButton.IsEnabled = -not $busy -and -not $script:demoMode
    $script:ui.DiskRows.IsEnabled = -not $busy
    $script:ui.AddDiskButton.IsEnabled = -not $busy -and $script:ui.DiskRows.Children.Count -lt 64
    $script:ui.PreviewButton.IsEnabled = -not $busy -and -not $script:demoMode -and $null -ne $script:ui.SubscriptionBox.SelectedItem
    $script:ui.EstimateButton.IsEnabled = $script:ui.PreviewButton.IsEnabled -and $null -ne $script:ui.SizeBox.SelectedItem
    $script:ui.DeployButton.IsEnabled = -not $busy -and -not $script:demoMode -and $null -ne $script:previewJson
    $script:ui.BusyBar.Visibility = if ($busy) { 'Visible' } else { 'Collapsed' }
}
function Clear-Preview {
    $script:previewJson = $null
    $script:reviewSnapshot = $null
    $script:ui.EstimateText.Text = if ($script:demoMode) { 'Live prices and subscription quotas are available in connected mode.' } else { '' }
    Update-Buttons
}
function Show-Failure($ErrorObject) {
    $message = if ($ErrorObject.Exception) { $ErrorObject.Exception.Message } else { [string]$ErrorObject }
    Add-Activity "ERROR: $message"
    $script:ui.StatusText.Text = 'Action failed. See Activity for details.'
    [void][Windows.MessageBox]::Show($script:window, $message, $script:window.Title, 'OK', 'Error')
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
        # Package discovery may suppress optional-provider lookups. EndInvoke throws
        # terminating failures, and the error stream holds actionable nonterminating ones.
        if ($finished.PowerShell.Streams.Error.Count) { throw ($finished.PowerShell.Streams.Error | Out-String) }
        $script:ui.StatusText.Text = 'Ready'
        & $finished.Done ($result | Select-Object -Last 1)
    } catch { Clear-Preview; Show-Failure $_ }
    finally {
        if ($finished.Data.ReportFile) {
            $script:lastReport = $finished.Data.ReportFile
            $script:ui.OpenReportButton.IsEnabled = $true
        }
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
function Get-UiOsType {
    if ($script:ui.OperatingSystemBox.SelectedItem) { return [string]$script:ui.OperatingSystemBox.SelectedItem.Id }
    return 'Windows'
}
function Get-UiImages([string]$OsType) {
    if ($OsType -eq 'Linux') {
        [pscustomobject]@{ Name='Ubuntu Server 24.04 LTS (x64 Gen2)'; Offer='ubuntu-24_04-lts'; Sku='server' }
        [pscustomobject]@{ Name='Ubuntu Server 26.04 LTS (x64 Gen2)'; Offer='ubuntu-26_04-lts'; Sku='server' }
    } else {
        [pscustomobject]@{ Name='Windows Server 2022 Datacenter (Gen2)'; Offer='WindowsServer'; Sku='2022-datacenter-g2' }
        [pscustomobject]@{ Name='Windows Server 2025 Datacenter (Gen2)'; Offer='WindowsServer'; Sku='2025-datacenter-g2' }
    }
}
function Add-BuilderDiskRow($Disk) {
    $row = [Windows.Controls.StackPanel]::new()
    $row.Orientation = 'Horizontal'
    $lun = [Windows.Controls.TextBlock]::new()
    $lun.Width = 48
    $lun.Margin = '0,10,0,0'
    $lun.Text = [string]$script:ui.DiskRows.Children.Count
    $size = [Windows.Controls.TextBox]::new()
    $size.Width = 99
    $size.Text = [string]$Disk.SizeGiB
    $type = [Windows.Controls.ComboBox]::new()
    $type.Width = 169
    $type.ItemsSource = @('StandardSSD_LRS','Premium_LRS')
    $type.SelectedItem = $Disk.Type
    $target = [Windows.Controls.TextBox]::new()
    $target.Width = 205
    $target.Text = $Disk.Target
    $remove = [Windows.Controls.Button]::new()
    $remove.Content = 'Remove'
    $remove.Margin = '0,4,0,12'
    $remove.Add_Click({
        param($Sender,$EventArgs)
        $rows = $script:ui.DiskRows.Children
        $rows.Remove($Sender.Parent)
        for ($i = 0; $i -lt $rows.Count; $i++) { $rows[$i].Tag.Lun.Text = [string]$i }
        Clear-Preview
    })
    $row.Tag = @{ Lun=$lun; Size=$size; Type=$type; Target=$target }
    foreach ($control in $lun,$size,$type,$target,$remove) { [void]$row.Children.Add($control) }
    $size.Add_TextChanged({ Clear-Preview })
    $target.Add_TextChanged({ Clear-Preview })
    $type.Add_SelectionChanged({ Clear-Preview })
    [void]$script:ui.DiskRows.Children.Add($row)
    Clear-Preview
}

function Get-UiDataDisks {
    $os = Get-UiOsType
    $disks = @(foreach ($row in $script:ui.DiskRows.Children) {
        $size = 0
        if (-not [int]::TryParse($row.Tag.Size.Text, [ref]$size)) { throw "Enter whole GiB for LUN $($row.Tag.Lun.Text)." }
        $target = $row.Tag.Target.Text.Trim()
        if ($os -eq 'Windows') { $target = $target.ToUpperInvariant() -replace ':$','' }
        [ordered]@{ SizeGiB=$size; Type=$row.Tag.Type.SelectedItem; Target=$target }
    })
    $errors = @(Test-BuilderDataDisks $disks $os)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    $disks
}

$script:ui.AddDiskButton.Add_Click({ Add-BuilderDiskRow @{ SizeGiB=128; Type='StandardSSD_LRS'; Target='' } })

function Update-OperatingSystemUi {
    $wasLoading = $script:loading
    $script:loading = $true
    try {
        $osType = Get-UiOsType
        $linux = $osType -eq 'Linux'
        if ($script:ui.DiskRows.Tag -ne $osType) {
            foreach ($row in $script:ui.DiskRows.Children) { $row.Tag.Target.Clear() }
            $script:ui.DiskRows.Tag = $osType
        }
        $script:ui.DiskTargetLabel.Text = if ($linux) { 'Mount point (ext4)' } else { 'Drive letter (NTFS)' }
        $hint = if ($linux) { 'Enter a path such as /data/files to format as ext4 and mount at boot.' } else { 'Enter E through Z to format as NTFS and assign a drive letter.' }
        $script:ui.DiskHelp.Text = "$hint Leave the target blank to attach an empty disk. Switching OS clears targets. Azure retains data disks when the VM is deleted."
        Set-Items 'ImageBox' @(Get-UiImages $osType)
        $script:ui.PasswordPanel.Visibility = if ($linux) { 'Collapsed' } else { 'Visible' }
        $script:ui.SshPanel.Visibility = if ($linux) { 'Visible' } else { 'Collapsed' }
        $script:ui.PasswordInput.Clear()
        $script:ui.SshKeyInput.Clear()
        $script:ui.DiskSizeLabel.Text = if ($linux) { 'OS disk size (GiB, minimum 30)' } else { 'OS disk size (GiB, minimum 127)' }
        $currentSize = 0
        if ([int]::TryParse($script:ui.DiskSizeBox.Text, [ref]$currentSize)) {
            if ($linux -and $currentSize -eq 127) { $script:ui.DiskSizeBox.Text = '30' }
            if (-not $linux -and $currentSize -lt 127) { $script:ui.DiskSizeBox.Text = '127' }
        }
        Show-Catalogue
    } finally { $script:loading = $wasLoading; Clear-Preview }
}
function Update-PackageSelection {
    $role = $script:ui.RoleBox.SelectedItem
    if (-not $role) { return }
    $script:ui.RoleDescription.Text = $role.description
    foreach ($id in $script:packageChecks.Keys) { $script:packageChecks[$id].IsChecked = $id -in @($role.packageIds) }
    Clear-Preview
}
function Show-Catalogue {
    $osType = Get-UiOsType
    $script:ui.CatalogText.Text = $script:catalog.CatalogPath
    $script:ui.PackagePanel.Children.Clear()
    $script:packageChecks = @{}
    foreach ($package in @($script:catalog.Packages | Where-Object { (Get-PackageOsType -Package $_) -eq $osType })) {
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
    Set-Items 'RoleBox' @($script:catalog.Roles | Where-Object { (Get-PackageOsType -Package $_) -eq $osType })
    $script:ui.RoleDescription.Text = if ($script:ui.RoleBox.Items.Count -eq 0) { "The selected catalogue has no $osType server functions. Open a compatible catalogue." } else { '' }
    Update-PackageSelection
}
function Get-UiPlan {
    $sub = $script:ui.SubscriptionBox.SelectedItem
    $location = $script:ui.LocationBox.SelectedItem
    $size = $script:ui.SizeBox.SelectedItem
    $subnet = $script:ui.SubnetBox.SelectedItem
    $group = $script:ui.ResourceGroupBox.SelectedItem
    $role = $script:ui.RoleBox.SelectedItem
    $image = $script:ui.ImageBox.SelectedItem
    $osType = Get-UiOsType
    if (-not ($sub -and $location -and $size -and $subnet -and $group -and $role -and $image)) {
        throw 'Select a subscription, resource group, region, size, subnet, server image and server function first.'
    }
    if ((Get-PackageOsType -Package $role) -ne $osType) { throw 'The selected server function does not support this operating system.' }
    $diskSize = 0
    if (-not [int]::TryParse($script:ui.DiskSizeBox.Text, [ref]$diskSize)) { throw 'OS disk size must be a whole number of GiB.' }
    $selected = @($script:packageChecks.Keys | Where-Object { $script:packageChecks[$_].IsChecked } | Sort-Object)
    $resolved = @(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $selected -OsType $osType)
    $tags = [ordered]@{}
    foreach ($key in @($script:additionalTags.Keys | Sort-Object)) { $tags[$key] = $script:additionalTags[$key] }
    $tags.Environment = $script:ui.EnvironmentBox.Text.Trim()
    $tags.Owner = $script:ui.OwnerBox.Text.Trim()
    $plan = [ordered]@{
        SchemaVersion=3; DataDisks=@(Get-UiDataDisks); OsType=$osType; SubscriptionId=[string]$sub.Id; TenantId=[string]$sub.TenantId
        ResourceGroupName=[string]$group.ResourceGroupName; Location=[string]$location.Location
        VmName=$script:ui.VmNameBox.Text.Trim(); VmSize=[string]$size.Name
        ImageOffer=[string]$image.Offer; ImageSku=[string]$image.Sku; AdminUsername=$script:ui.AdminBox.Text.Trim()
        SshPublicKey=$(if ($osType -eq 'Linux') { $script:ui.SshKeyInput.Text.Trim() } else { '' })
        SubnetId=[string]$subnet.Id; OsDiskType=[string]$script:ui.DiskTypeBox.SelectedItem; OsDiskSizeGB=$diskSize
        RoleId=[string]$role.id; PackageIds=@($resolved | ForEach-Object { $_.id })
        Tags=$tags
        CreatedUtc=$script:createdUtc
    }
    $errors = @(Test-BuildPlan -Plan $plan)
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
    return $plan
}
function Get-PreviewPassword($Plan) {
    if ((Get-BuildOsType -Plan $Plan) -eq 'Linux') { return $null }
    $password = $script:ui.PasswordInput.SecurePassword.Copy()
    if ($password.Length -lt 12) { $password.Dispose(); throw 'Enter an administrator password of at least 12 characters. Azure also checks complexity.' }
    return $password
}
function Get-PlanReview($Plan) {
    $packages = @(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $Plan.PackageIds -OsType (Get-BuildOsType -Plan $Plan))
    $inventory = if ($packages.Count) { ($packages | ForEach-Object { "  $($_.name) $($_.version) [$($_.id)]" }) -join "`n" } else { '  No application packages selected.' }
    $image = Get-BuildImageReference -Plan $Plan
    $volumes = @(for ($lun=0; $lun -lt $Plan.DataDisks.Count; $lun++) {
        $entry = $Plan.DataDisks[$lun]
        $action = if (-not $entry.Target) { 'attach only' } elseif ($Plan.OsType -eq 'Windows') { "NTFS $($entry.Target):" } else { "ext4 $($entry.Target)" }
        "  LUN $lun | $($entry.SizeGiB) GiB | $($entry.Type) | $action"
    })
    if (-not $volumes.Count) { $volumes = @('  None') }
    return "BUILD PLAN`n$($Plan.VmName) | $($Plan.Location) | $($Plan.VmSize)`nIMAGE: $($image.Publisher):$($image.Offer):$($image.Sku):$($image.Version)`n`nDATA DISKS`n$($volumes -join "`n")`n`nAPPLICATION ORDER`n$inventory`n`nCONFIGURATION (no passwords or private keys)`n$($Plan | ConvertTo-Json -Depth 12)"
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
function Start-BuilderAzureSignIn {
    Start-BuilderTask 'Signing in to Azure. Follow the login prompt or Activity instructions.' {
        param($Data)
        [pscustomobject]@{ Subscriptions=@(Connect-BuilderAzure -UseDeviceAuthentication:$Data.DeviceLogin) }
    } @{ DeviceLogin=[bool]$script:ui.DeviceLogin.IsChecked } {
        param($Result)
        $script:ui.ConnectionText.Text = 'Connected. Select a subscription and region to load current Azure inventory.'
        Set-Items 'SubscriptionBox' $Result.Subscriptions
        $script:ui.MainTabs.SelectedIndex = 0
    }
}

function Complete-BuilderAzModuleCheck($Result) {
    if (-not $Result.Missing.Count) { Start-BuilderAzureSignIn; return }

    $message = "Install these modules from PowerShell Gallery (PSGallery) for your Windows account?`n`n$($Result.Missing -join [Environment]::NewLine)`n`nAzure sign-in will open when setup finishes."
    $answer = [Windows.MessageBox]::Show($script:window, $message, 'Install Azure PowerShell modules', 'YesNo', 'Question', 'No')
    if ($answer -ne 'Yes') {
        $script:ui.StatusText.Text = 'Module setup skipped. Select Connect to Azure to try again.'
        Add-Activity $script:ui.StatusText.Text
        return
    }
    Start-BuilderTask 'Installing required Azure PowerShell modules' {
        Install-BuilderAzModule -Confirm:$false
    } @{} { Start-BuilderAzureSignIn }
}

$script:ui.ConnectButton.Add_Click({
    if ($script:demoMode) { return }
    try {
        Clear-Preview
        $script:ui.MainTabs.SelectedIndex = 4
        Start-BuilderTask 'Checking required Azure PowerShell modules' {
            [pscustomobject]@{ Missing = @(Get-BuilderMissingAzModule) }
        } @{} { param($Result); Complete-BuilderAzModuleCheck $Result }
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
$script:ui.OperatingSystemBox.Add_SelectionChanged({
    if (-not $script:loading) {
        try { Update-OperatingSystemUi } catch { Show-Failure $_ }
    }
})
$script:ui.LoadSshKeyButton.Add_Click({
    try {
        $dialog = [Microsoft.Win32.OpenFileDialog]::new()
        $dialog.Filter = 'SSH public key (*.pub)|*.pub'
        if ($dialog.ShowDialog($script:window)) {
            $file = Get-Item -LiteralPath $dialog.FileName
            if ($file.Length -gt 16KB) { throw 'Choose an SSH public key file smaller than 16 KB.' }
            $key = [IO.File]::ReadAllText($file.FullName).Trim()
            if ($key -notmatch '^(ssh-rsa|ssh-ed25519)[ \t]+' -or $key -match '[\r\n]' -or $key -match 'PRIVATE KEY') {
                throw 'Choose a single-line RSA or ED25519 public key (.pub), never a private key.'
            }
            $script:ui.SshKeyInput.Text = $key
        }
    } catch { Show-Failure $_ }
})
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
            Add-Activity "Exported plan without passwords or private keys: $($dialog.FileName)"
        }
    } catch { Show-Failure $_ }
})
function Apply-ImportedPlan($Plan, $Inventory) {
    $script:loading = $true
    try {
        $osType = Get-BuildOsType -Plan $Plan
        Set-Items 'OperatingSystemBox' $script:ui.OperatingSystemBox.ItemsSource 'Id' $osType
        Update-OperatingSystemUi
        Set-Items 'LocationBox' $script:ui.LocationBox.ItemsSource 'Location' $Plan.Location
        Set-Items 'ResourceGroupBox' $script:ui.ResourceGroupBox.ItemsSource 'ResourceGroupName' $Plan.ResourceGroupName
        Set-Items 'SizeBox' $Inventory.Sizes 'Name' $Plan.VmSize
        Set-Items 'SubnetBox' $Inventory.Subnets 'Id' $Plan.SubnetId
        Set-Items 'RoleBox' @($script:catalog.Roles | Where-Object { (Get-PackageOsType -Package $_) -eq $osType }) 'id' $Plan.RoleId
        $script:ui.VmNameBox.Text = $Plan.VmName
        $script:ui.AdminBox.Text = $Plan.AdminUsername
        if ($osType -eq 'Linux') {
            Set-Items 'ImageBox' @(Get-UiImages $osType) 'Offer' $Plan.ImageOffer
            $script:ui.SshKeyInput.Text = $Plan.SshPublicKey
        } else { Set-Items 'ImageBox' @(Get-UiImages $osType) 'Sku' $Plan.ImageSku }
        $script:ui.DiskTypeBox.SelectedItem = $Plan.OsDiskType
        $script:ui.DiskSizeBox.Text = [string]$Plan.OsDiskSizeGB
        $script:ui.DiskRows.Children.Clear()
        if ($Plan.SchemaVersion -eq 3) { foreach ($disk in $Plan.DataDisks) { Add-BuilderDiskRow $disk } }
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
        Add-Activity $(if ($osType -eq 'Linux') { 'Imported Ubuntu plan and SSH public key. Run Azure preview before deployment.' } else { 'Imported Windows plan. Re-enter the password and run Azure preview.' })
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
        $osType = Get-BuildOsType -Plan $plan
        [void]@(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $plan.PackageIds -OsType $osType)
        if (-not @($script:catalog.Roles | Where-Object { $_.id -eq $plan.RoleId -and (Get-PackageOsType -Package $_) -eq $osType }).Count) { throw 'The plan server function is missing or incompatible with its operating system.' }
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
$script:ui.EstimateButton.Add_Click({
    if ($script:demoMode) { return }
    try {
        Clear-Preview
        $sub = $script:ui.SubscriptionBox.SelectedItem
        $sku = $script:ui.SizeBox.SelectedItem
        $size = 0
        if (-not [int]::TryParse($script:ui.DiskSizeBox.Text, [ref]$size) -or $size -lt 1 -or $size -gt 4095) {
            throw 'Enter an OS disk size from 1 to 4095 GiB to estimate the build.'
        }
        $plan = @{
            Location = $script:ui.LocationBox.SelectedItem.Location; VmSize = $sku.Name; OsType = Get-UiOsType
            OsDiskType = $script:ui.DiskTypeBox.SelectedItem; OsDiskSizeGB = $size
            DataDisks = @(Get-UiDataDisks)
        }
        Start-BuilderTask 'Checking retail prices and subscription vCPU quota' {
            param($Data)
            $context = Get-BuilderContext -SubscriptionId $Data.Subscription -TenantId $Data.Tenant
            $quota = Get-BuilderCpuQuota -Sku $Data.Sku -Location $Data.Plan.Location -Context $context
            $cost = Get-BuilderRetailEstimate -Plan $Data.Plan
            [pscustomobject]@{ Summary = "$($cost.Summary)`n$($quota.Summary)" }
        } @{ Subscription=$sub.Id; Tenant=$sub.TenantId; Sku=$sku; Plan=$plan } {
            param($Result)
            $script:ui.EstimateText.Text = $Result.Summary
        }
    } catch { Show-Failure $_ }
})
$script:ui.PreviewButton.Add_Click({
    try {
        Clear-Preview
        $plan = Get-UiPlan
        $password = Get-PreviewPassword $plan
        $script:ui.ReviewText.Text = Get-PlanReview $plan
        Start-BuilderTask 'Validating deployment and requesting Azure What-If' {
            param($Data)
            $context = Get-BuilderContext -SubscriptionId $Data.Plan.SubscriptionId -TenantId $Data.Plan.TenantId
            $preview = Test-BuilderDeployment -Plan $Data.Plan -AdminPassword $Data.AdminPassword -Context $context
            $cost = Get-BuilderRetailEstimate -Plan $Data.Plan
            [pscustomobject]@{ Plan=$Data.Plan; Preview=$preview; Cost=$cost; CheckedUtc=[datetimeoffset]::UtcNow; Estimate="$($cost.Summary)`n$($preview.Quota.Summary)" }
        } @{ Plan=$plan; AdminPassword=$password } {
            param($Result)
            if (-not $Result.Preview.Valid) { throw 'Azure validation did not pass.' }
            $script:previewJson = $Result.Plan | ConvertTo-Json -Depth 12 -Compress
            $script:reviewSnapshot = @{ CheckedUtc=$Result.CheckedUtc; Cost=$Result.Cost; Quota=$Result.Preview.Quota }
            $script:ui.EstimateText.Text = $Result.Estimate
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
            "New data disks: $($plan.DataDisks.Count). Format targets: $(@($plan.DataDisks | Where-Object { $_.Target } | ForEach-Object { $_.Target }) -join ', ')`n`nCreate $($plan.VmName) in $($plan.ResourceGroupName), $($plan.Location), subscription $($plan.SubscriptionId)?`n`n$($script:ui.EstimateText.Text)`n`nThis creates billable resources and executes the reviewed application packages.",
            'Deploy reviewed build', 'YesNo', 'Question', 'No')
        if ($answer -ne 'Yes') { return }
        $password = Get-PreviewPassword $plan
        $snapshot = $script:reviewSnapshot
        $snapshot.ApprovedUtc = [datetimeoffset]::UtcNow
        $script:lastReport = $null
        $script:ui.OpenReportButton.IsEnabled = $false
        Clear-Preview
        $script:ui.MainTabs.SelectedIndex = 4
        Start-BuilderTask 'Deploying server and applications; keep this window open' {
            param($Data)
            $logger = { param($Message); $Data.LogQueue.Enqueue([string]$Message) }
            $saved = { param($Path); $Data.ReportFile = $Path }
            Invoke-BuilderDeployment -Plan $Data.Plan -AdminPassword $Data.AdminPassword -Catalog $Data.Catalog -ReviewSnapshot $Data.Snapshot -Log $logger -OnReportSaved $saved -Confirm:$false
        } @{ Plan=$plan; AdminPassword=$password; Catalog=$script:catalog; Snapshot=$snapshot; ReportFile=$null } {
            param($Result)
            $script:ui.PasswordInput.Clear()
            Add-Activity "Deployment $($Result.DeploymentName) completed."
            $script:ui.StatusText.Text = if ($Result.RebootRequired) { 'Build completed. A controlled reboot is required.' } else { 'Build completed successfully.' }
        }
    } catch { Show-Failure $_ }
})
$script:ui.OpenReportButton.Add_Click({
    try {
        if (-not $script:lastReport -or -not [IO.File]::Exists($script:lastReport)) { throw 'The report file is no longer available at its saved location.' }
        Start-Process -FilePath $script:lastReport -ErrorAction Stop
    } catch { Show-Failure $_ }
})
foreach ($name in 'VmNameBox','AdminBox','SshKeyInput','DiskSizeBox','EnvironmentBox','OwnerBox') {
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

Set-Items 'OperatingSystemBox' @([pscustomobject]@{ Id='Windows'; Name='Windows Server' }, [pscustomobject]@{ Id='Linux'; Name='Ubuntu Server LTS' })
Set-Items 'DiskTypeBox' @('StandardSSD_LRS','Premium_LRS')
Update-OperatingSystemUi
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
    Add-BuilderDiskRow @{ SizeGiB=128; Type='StandardSSD_LRS'; Target='e:' }
    if ((Get-UiPlan).DataDisks[0].Target -ne 'E') { throw 'Windows drive letter normalization failed.' }
    # Exercise both OS selectors, authentication controls and actual role-selection events.
    $keyBytes = [byte[]](0,0,0,11) + [Text.Encoding]::ASCII.GetBytes('ssh-ed25519') + [byte[]](0,0,0,32) + [byte[]](1..32)
    $demoPublicKey = 'ssh-ed25519 ' + [Convert]::ToBase64String($keyBytes) + ' asb-demo-only'
    $linuxPlan = $null
    foreach ($osType in 'Windows','Linux') {
        Set-Items 'OperatingSystemBox' $script:ui.OperatingSystemBox.ItemsSource 'Id' $osType
        if ($osType -eq 'Linux') {
            if ($script:ui.PasswordPanel.Visibility -ne 'Collapsed' -or $script:ui.SshPanel.Visibility -ne 'Visible') { throw 'Ubuntu must display public-key authentication only.' }
            $caught = $false
            try { [void](Get-UiPlan) } catch { $caught = $true }
            if (-not $caught) { throw 'Ubuntu must reject an empty SSH public key.' }
            $script:ui.SshKeyInput.Text = '-----BEGIN OPENSSH PRIVATE KEY-----'
            $caught = $false
            try { [void](Get-UiPlan) } catch { $caught = $true }
            if (-not $caught) { throw 'Ubuntu must reject private key text.' }
            if ($script:ui.DiskRows.Children[0].Tag.Target.Text) { throw 'OS switch retained disk target.' }
            $script:ui.DiskRows.Children[0].Tag.Target.Text = '/data/files'
            $script:ui.SshKeyInput.Text = $demoPublicKey
            if ($script:ui.PasswordInput.SecurePassword.Length -ne 0) { throw 'Switching to Ubuntu must clear the Windows password.' }
        } elseif ($script:ui.SshPanel.Visibility -ne 'Collapsed') { throw 'Windows must hide SSH-key controls.' }
        foreach ($role in @($script:ui.RoleBox.Items)) {
            if ((Get-PackageOsType -Package $role) -ne $osType) { throw 'Incompatible role was displayed.' }
            $script:ui.RoleBox.SelectedItem = $role
            $rolePlan = Get-UiPlan
            foreach ($packageId in $role.packageIds) {
                if ($packageId -notin $rolePlan.PackageIds) { throw "Role selection did not include $packageId." }
            }
            foreach ($package in @(Resolve-BuildPackages -Catalog $script:catalog -PackageIds $rolePlan.PackageIds -OsType $osType)) {
                if ((Get-PackageOsType -Package $package) -ne $osType) { throw 'Incompatible package entered a build.' }
            }
            if ($osType -eq 'Linux' -and @($role.packageIds).Count -gt 0) { $linuxPlan = $rolePlan }
        }
        if ($osType -eq 'Linux') {
            foreach ($ubuntuImage in @($script:ui.ImageBox.Items)) {
                $script:previewJson = 'previous-preview'
                $script:ui.ImageBox.SelectedItem = $ubuntuImage
                $imagePlan = Get-UiPlan
                if ($imagePlan.ImageOffer -ne $ubuntuImage.Offer -or $imagePlan.ImageSku -ne 'server') { throw 'Ubuntu image selection did not reach the build plan.' }
                $parameters = New-BuildParameters -Plan $imagePlan
                if ($parameters.ContainsKey('adminPassword') -or $parameters.sshPublicKey -ne $demoPublicKey) { throw 'Ubuntu parameters must contain a public key and no password.' }
                if ($null -ne (Get-PreviewPassword $imagePlan)) { throw 'Ubuntu preview must not require a password.' }
            }
        } else { $script:ui.PasswordInput.Password = 'OfflineGuiTestOnly!9287' }
    }
    if ($null -eq $linuxPlan) { throw 'Expected an Ubuntu application role in the bundled catalogue.' }
    $inventory = @{ Sizes=$script:ui.SizeBox.ItemsSource; Subnets=$script:ui.SubnetBox.ItemsSource }
    Apply-ImportedPlan $linuxPlan $inventory
    $importedLinux = Get-UiPlan
    if ($importedLinux.DataDisks[0].Target -ne '/data/files' -or $importedLinux.OsType -ne 'Linux' -or $importedLinux.SshPublicKey -ne $demoPublicKey -or ($importedLinux.PackageIds -join ',') -ne ($linuxPlan.PackageIds -join ',')) {
        throw 'Ubuntu plan import must restore OS, SSH public key and package selection.'
    }
    # Importing a legacy Windows recipe also switches the UI back correctly.
    $legacyPlan = [ordered]@{}
    foreach ($key in $plan.Keys) {
        if ($key -notin @('OsType','ImageOffer','SshPublicKey','DataDisks')) { $legacyPlan[$key] = $plan[$key] }
    }
    $legacyPlan.SchemaVersion = 1
    Apply-ImportedPlan $legacyPlan $inventory
    if ((Get-UiPlan).OsType -ne 'Windows' -or $script:ui.SshKeyInput.Text) { throw 'Legacy Windows imports must restore Windows and clear SSH input.' }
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
    if ($script:ui.DeployButton.IsEnabled -or $script:ui.PreviewButton.IsEnabled -or $script:ui.EstimateButton.IsEnabled) { throw 'Demo must never enable live Azure operations.' }
    # Exercise the same asynchronous runspace and dispatcher path used by Azure tasks.
    $script:smokeWorkerValue = $null
    Start-BuilderTask 'Checking asynchronous GUI worker' {
        param($Data)
        Get-Command 'Missing-OptionalBuilderTestCommand' -ErrorAction Ignore
        $Data.ReportFile = 'synthetic-report.html'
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
    if (-not $script:ui.OpenReportButton.IsEnabled -or $script:lastReport -ne 'synthetic-report.html') { throw 'Activity did not receive the report path from its worker.' }
    $script:lastReport = $null
    $script:ui.OpenReportButton.IsEnabled = $false
    $script:window.Show()
    $script:window.UpdateLayout()
    if ($ScreenshotPath) {
        $target = [IO.Path]::GetFullPath($ScreenshotPath)
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target)) | Out-Null
        foreach ($captureOs in 'Windows','Linux') {
            $capturePath = $target
            if ($captureOs -eq 'Linux') {
                Apply-ImportedPlan $linuxPlan $inventory
                $capturePath = Join-Path ([IO.Path]::GetDirectoryName($target)) ([IO.Path]::GetFileNameWithoutExtension($target) + '-ubuntu.png')
            }
            $script:window.UpdateLayout()
            $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new([int]$script:window.ActualWidth, [int]$script:window.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
            $bitmap.Render($script:window)
            $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
            $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
            $file = [IO.File]::Create($capturePath)
            try { $encoder.Save($file) } finally { $file.Dispose() }
        }
    }
    $script:window.Close()
    Write-Output 'PASS: Windows/Ubuntu WPF controls, images, authentication, OS-filtered roles, legacy/Linux imports, preview invalidation, deployment guard and asynchronous worker.'
} else {
    $script:timer.Start()
    try { [void]$script:window.ShowDialog() } finally { $script:timer.Stop() }
}
