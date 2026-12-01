# Windows PowerShell 5.1 bootstrap; do not use PowerShell 7-only syntax or APIs here.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-SetupPowerShellCandidates {
    $paths = New-Object 'Collections.Generic.List[string]'
    foreach ($root in @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not [string]::IsNullOrWhiteSpace($root)) {
            foreach ($folder in @('7','7-lts')) { $paths.Add((Join-Path $root ("PowerShell\$folder\pwsh.exe"))) }
        }
    }
    foreach ($command in @(Get-Command pwsh.exe -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $paths.Add($command.Source)
    }
    return @($paths | Select-Object -Unique)
}

function Invoke-SetupPowerShellVersion {
    param([string]$Path)
    $output = @(& $Path -NoLogo -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()' 2>&1)
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Find-BuilderPowerShell {
    [CmdletBinding()]
    param()
    $found = New-Object 'Collections.Generic.List[object]'
    foreach ($candidate in @(Get-SetupPowerShellCandidates)) {
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -or [IO.Path]::GetFileName($candidate) -ine 'pwsh.exe') { continue }
        try {
            $result = Invoke-SetupPowerShellVersion -Path $candidate
            $lines = @($result.Output)
            if ($result.ExitCode -ne 0 -or $lines.Count -ne 1) { continue }
            $versionText = ([string]$lines[0]).Trim()
            if ($versionText -notmatch '^7\.\d+\.\d+(?:\.\d+)?$') { continue }
            $version = [version]$versionText
            if ($version -lt [version]'7.2' -or $version -ge [version]'8.0') { continue }
            $found.Add([pscustomobject]@{ Path = [IO.Path]::GetFullPath($candidate); Version = $version })
        }
        catch { Write-Verbose "Could not verify PowerShell executable '$candidate'." }
    }
    return $found | Sort-Object Version -Descending | Select-Object -First 1
}

function Get-BuilderPowerShellArchitecture {
    [CmdletBinding()]
    param()
    $architecture = [string]$env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($architecture)) { $architecture = $env:PROCESSOR_ARCHITECTURE }
    switch ($architecture.ToUpperInvariant()) {
        'AMD64' { return 'x64' }
        'ARM64' { return 'arm64' }
        default { throw "Unsupported Windows architecture '$architecture'. This installer supports 64-bit x64 and ARM64 Windows only." }
    }
}

function Assert-SetupHttpsUri {
    param([Parameter(Mandatory)][uri]$Uri, [Parameter(Mandatory)][string[]]$AllowedHosts)
    if (-not $Uri.IsAbsoluteUri -or $Uri.Scheme -ine 'https' -or -not $Uri.IsDefaultPort -or
        -not [string]::IsNullOrEmpty($Uri.UserInfo) -or -not [string]::IsNullOrEmpty($Uri.Fragment) -or
        $AllowedHosts -inotcontains $Uri.DnsSafeHost) {
        throw 'Only HTTPS URLs on the official PowerShell/GitHub release hosts are permitted.'
    }
}

function Invoke-SetupHttp {
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][string[]]$AllowedHosts, [string]$OutFile, [ref]$OutFileCreated)
    $currentUri = [uri]$Uri
    $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $previousProtocol -bor [Net.SecurityProtocolType]::Tls12
        for ($redirect = 0; $redirect -le 8; $redirect++) {
            Assert-SetupHttpsUri -Uri $currentUri -AllowedHosts $AllowedHosts
            $request = [Net.HttpWebRequest]::Create($currentUri)
            $request.AllowAutoRedirect = $false
            $request.Timeout = 30000
            $request.ReadWriteTimeout = 30000
            $request.UserAgent = 'AzureServerBuilder-PowerShellSetup/1.0'
            $request.Accept = '*/*'
            $response = $null
            try {
                $response = $request.GetResponse()
                $status = [int]$response.StatusCode
                if ($status -in @(301,302,303,307,308)) {
                    $location = $response.Headers['Location']
                    if ([string]::IsNullOrWhiteSpace($location)) { throw 'Release download redirect did not include a destination.' }
                    $currentUri = [uri]::new($currentUri, $location)
                    continue
                }
                if ($status -ne 200) { throw "Official release server returned HTTP $status." }
                $stream = $response.GetResponseStream()
                try {
                    if ($OutFile) {
                        # CreateNew fails rather than overwriting a pre-existing path.
                        $destination = [IO.File]::Open($OutFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                        if ($null -ne $OutFileCreated) { $OutFileCreated.Value = $true }
                        try { $stream.CopyTo($destination) } finally { $destination.Dispose() }
                        return
                    }
                    $reader = New-Object IO.StreamReader($stream)
                    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
                }
                finally { $stream.Dispose() }
            }
            finally { if ($null -ne $response) { $response.Close() } }
        }
        throw 'Too many redirects while retrieving the official release.'
    }
    finally { [Net.ServicePointManager]::SecurityProtocol = $previousProtocol }
}

function Get-SetupJson {
    param([string]$Uri, [string[]]$AllowedHosts)
    $text = Invoke-SetupHttp -Uri $Uri -AllowedHosts $AllowedHosts
    return $text | ConvertFrom-Json -ErrorAction Stop
}

function Get-SetupReleaseAsset {
    param([object]$Release, [string]$Name, [string]$Tag)
    $matches = @($Release.assets | Where-Object { $_.name -ceq $Name })
    if ($matches.Count -gt 1) { throw "Release '$Tag' contains ambiguous duplicate asset '$Name'." }
    if ($matches.Count -eq 0) { return $null }
    $expected = 'https://github.com/PowerShell/PowerShell/releases/download/{0}/{1}' -f $Tag, $Name
    if ([string]$matches[0].browser_download_url -cne $expected) { throw "Release asset '$Name' does not use the expected official download URL." }
    return $matches[0]
}

function Get-BuilderPowerShellInstallerInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('x64','arm64')][string]$Architecture)
    $metadata = Get-SetupJson -Uri 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/tools/metadata.json' -AllowedHosts @('raw.githubusercontent.com')
    if ($null -eq $metadata.PSObject.Properties['LTSReleaseTag']) { throw 'Official metadata did not contain LTSReleaseTag.' }
    $tags = @($metadata.LTSReleaseTag | Where-Object { $_ -is [string] -and $_ -cmatch '^v7\.\d+\.\d+$' -and [version]$_.Substring(1) -ge [version]'7.2' } |
        Sort-Object { [version]$_.Substring(1) } -Descending -Unique)
    if ($tags.Count -eq 0) { throw 'Official metadata did not identify a supported stable PowerShell 7 LTS release.' }
    foreach ($tag in $tags) {
        $release = Get-SetupJson -Uri ("https://api.github.com/repos/PowerShell/PowerShell/releases/tags/$tag") -AllowedHosts @('api.github.com')
        foreach ($field in @('tag_name','draft','prerelease','assets')) {
            if ($null -eq $release.PSObject.Properties[$field]) { throw "Official release metadata is missing '$field'." }
        }
        if ($release.tag_name -cne $tag -or $release.draft -isnot [bool] -or $release.prerelease -isnot [bool] -or $release.draft -or $release.prerelease) {
            throw "Official release '$tag' did not match a published stable release."
        }
        $version = $tag.Substring(1)
        $fileName = "PowerShell-$version-win-$Architecture.msi"
        $asset = Get-SetupReleaseAsset -Release $release -Name $fileName -Tag $tag
        if ($null -eq $asset) { continue }
        $hash = $null
        $digestProperty = $asset.PSObject.Properties['digest']
        if ($null -ne $digestProperty -and -not [string]::IsNullOrWhiteSpace([string]$digestProperty.Value)) {
            if ([string]$digestProperty.Value -notmatch '^sha256:([0-9a-fA-F]{64})$') { throw "Release asset '$fileName' has an invalid SHA256 digest." }
            $hash = $Matches[1].ToUpperInvariant()
        }
        else {
            $checksums = Get-SetupReleaseAsset -Release $release -Name 'hashes.sha256' -Tag $tag
            if ($null -eq $checksums) { throw "Release '$tag' provides neither an asset SHA256 digest nor hashes.sha256." }
            $text = Invoke-SetupHttp -Uri $checksums.browser_download_url -AllowedHosts @('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com','github-releases.githubusercontent.com')
            $foundHashes = @()
            foreach ($line in ($text -split '\r?\n')) {
                if ($line -match '^\s*([0-9a-fA-F]{64})[ \t]+\*?(.+?)\s*$' -and $Matches[2] -ceq $fileName) { $foundHashes += $Matches[1].ToUpperInvariant() }
            }
            if ($foundHashes.Count -ne 1) { throw "Checksum file must contain exactly one SHA256 entry for '$fileName'." }
            $hash = $foundHashes[0]
        }
        return [pscustomobject]@{ Version = $version; Architecture = $Architecture; FileName = $fileName; DownloadUri = [string]$asset.browser_download_url; Sha256 = $hash }
    }
    throw "No supported PowerShell 7 LTS MSI is available for '$Architecture'. A newer stable release may use another packaging format."
}

function Get-SetupAuthenticodeSignature {
    param([string]$Path)
    return Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
}

function Assert-SetupMicrosoftSignature {
    param([string]$Path)
    $signature = Get-SetupAuthenticodeSignature -Path $Path
    if ([string]$signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate) { throw 'Installer Authenticode signature is not valid.' }
    $subject = [string]$signature.SignerCertificate.Subject
    if ($subject -notmatch '(?:^|,\s*)CN=Microsoft Corporation(?:,|$)' -or $subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
        throw 'Installer is not signed by Microsoft Corporation.'
    }
}

function Save-BuilderPowerShellInstaller {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory)][object]$Info, [Parameter(Mandatory)][string]$DestinationDirectory)
    foreach ($field in @('Version','Architecture','FileName','DownloadUri','Sha256')) {
        if ($null -eq $Info.PSObject.Properties[$field]) { throw "Installer information is missing '$field'." }
    }
    if ([string]$Info.Version -notmatch '^7\.\d+\.\d+$' -or [version]$Info.Version -lt [version]'7.2' -or $Info.Architecture -cnotin @('x64','arm64') -or
        [string]$Info.Sha256 -notmatch '^[0-9a-fA-F]{64}$') { throw 'Installer information has an unsupported version, architecture, or SHA256.' }
    $expectedName = 'PowerShell-{0}-win-{1}.msi' -f $Info.Version, $Info.Architecture
    $expectedUri = 'https://github.com/PowerShell/PowerShell/releases/download/v{0}/{1}' -f $Info.Version, $expectedName
    if ($Info.FileName -cne $expectedName -or [string]$Info.DownloadUri -cne $expectedUri) { throw 'Installer information does not identify an allowed official PowerShell release MSI.' }
    $directory = [IO.Path]::GetFullPath($DestinationDirectory)
    if (-not $PSCmdlet.ShouldProcess($directory, "Download and verify official PowerShell $($Info.Version) $($Info.Architecture) MSI")) { return }
    [void][IO.Directory]::CreateDirectory($directory)
    $path = Join-Path $directory (([guid]::NewGuid().ToString('N')) + '-' + $expectedName)
    $ownsDownload = $false
    try {
        if (Test-Path -LiteralPath $path) { throw 'The unique installer download path already exists.' }
        Invoke-SetupHttp -Uri $Info.DownloadUri -AllowedHosts @('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com','github-releases.githubusercontent.com') -OutFile $path -OutFileCreated ([ref]$ownsDownload)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'The release download did not produce an installer file.' }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $Info.Sha256) { throw 'Downloaded installer SHA256 does not match the official release digest.' }
        Assert-SetupMicrosoftSignature -Path $path
        return $path
    }
    catch {
        if ($ownsDownload -and (Test-Path -LiteralPath $path -PathType Leaf)) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        throw
    }
}

function Test-SetupAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    finally { $identity.Dispose() }
}

function Start-SetupMsi {
    param([string]$InstallerPath, [bool]$Elevate)
    $arguments = '/i "{0}" /passive /norestart ADD_PATH=1 REGISTER_MANIFEST=1 ENABLE_PSREMOTING=0 /L*v "{0}.install.log"' -f $InstallerPath
    $options = @{ FilePath = (Join-Path $env:SystemRoot 'System32\msiexec.exe'); ArgumentList = $arguments; Wait = $true; PassThru = $true; WindowStyle = 'Hidden'; ErrorAction = 'Stop' }
    if ($Elevate) { $options.Verb = 'RunAs' }
    return Start-Process @options
}

function Invoke-BuilderPowerShellInstall {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedSha256
    )
    $path = [IO.Path]::GetFullPath($InstallerPath)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or [IO.Path]::GetExtension($path) -ine '.msi') { throw 'InstallerPath must identify an existing MSI file.' }
    if (-not $PSCmdlet.ShouldProcess($path, 'Install PowerShell 7 for this computer')) { return }
    # Keep the verified bytes readable by Windows Installer and protected from replacement.
    $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ((Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -ine $ExpectedSha256) {
            throw 'Installer SHA256 does not match the official release digest.'
        }
        Assert-SetupMicrosoftSignature -Path $path
        $process = Start-SetupMsi -InstallerPath $path -Elevate (-not (Test-SetupAdministrator))
    }
    catch {
        $exception = $_.Exception
        while ($null -ne $exception) {
            if ($exception -is [ComponentModel.Win32Exception] -and $exception.NativeErrorCode -eq 1223) {
                throw (New-Object OperationCanceledException('PowerShell installation was cancelled at the Windows elevation prompt.'))
            }
            $exception = $exception.InnerException
        }
        throw
    }
    finally { $stream.Dispose() }
    switch ([int]$process.ExitCode) {
        0 { return [pscustomobject]@{ ExitCode = 0; RebootRequired = $false } }
        3010 { return [pscustomobject]@{ ExitCode = 3010; RebootRequired = $true } }
        1602 { throw (New-Object OperationCanceledException('PowerShell installation was cancelled.')) }
        1641 { throw 'The MSI unexpectedly initiated a restart despite /norestart. Verify the installation after Windows returns.' }
        default { throw "PowerShell installation failed with MSI exit code $($process.ExitCode)." }
    }
}

Export-ModuleMember -Function Find-BuilderPowerShell, Get-BuilderPowerShellArchitecture, Get-BuilderPowerShellInstallerInfo, Save-BuilderPowerShellInstaller, Invoke-BuilderPowerShellInstall
