#requires -Version 7.2
# Exercise discovery, installation and retries without touching the user's modules.
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Azure.psm1') -Force -PassThru
$passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:passed++
}
function Assert-Fails([scriptblock]$Action, [string]$Pattern) {
    try { & $Action } catch {
        Assert-True ($_.Exception.Message -match $Pattern) "Expected '$Pattern', got '$($_.Exception.Message)'"
        return
    }
    throw "FAIL: Expected failure matching '$Pattern'."
}

$state = @{
    Installed = @('Az.Accounts')
    Commands = @('Install-PSResource', 'Install-Module')
    Calls = [Collections.Generic.List[object]]::new()
    Fail = 'Az.Compute'
    Undiscoverable = ''
}
try {
    & $module {
        param($Fixture)
        $script:fixture = $Fixture
        function script:Get-Module { param($Name, [switch]$ListAvailable)
            if (-not $ListAvailable) { throw 'Expected an installed module lookup' }
            if ($Name -in $script:fixture.Installed) { $Name }
        }
        function script:Get-Command { [CmdletBinding()]param($Name)
            if ($Name -in $script:fixture.Commands) { $Name }
        }
        function script:Record-Install($Provider, $Parameters) {
            $script:fixture.Calls.Add(@{ Provider = $Provider; Parameters = $Parameters })
            if ($Parameters.Name -eq $script:fixture.Fail) { throw 'Simulated Gallery failure' }
            if ($Parameters.Name -ne $script:fixture.Undiscoverable) { $script:fixture.Installed += $Parameters.Name }
        }
        function script:Install-PSResource {
            [CmdletBinding(SupportsShouldProcess)]param($Name, $Repository, $Scope, [switch]$TrustRepository, [switch]$Quiet)
            Record-Install 'PSResourceGet' $PSBoundParameters
        }
        function script:Install-Module {
            [CmdletBinding(SupportsShouldProcess)]param($Name, $Repository, $Scope, [switch]$Force, [switch]$AllowClobber)
            Record-Install 'PowerShellGet' $PSBoundParameters
        }
    } $state

    Assert-True ((@(Get-BuilderMissingAzModule) -join ',') -eq 'Az.Resources,Az.Compute,Az.Network') 'Only missing modules should be offered'
    Install-BuilderAzModule -WhatIf
    Assert-True ($state.Calls.Count -eq 0) 'WhatIf must not install anything'
    Assert-Fails { Install-BuilderAzModule } 'Az.Compute.*Simulated Gallery failure'
    Assert-True (($state.Calls.Parameters.Name -join ',') -eq 'Az.Resources,Az.Compute') 'The first failed install must stop the operation'
    $state.Fail = ''
    $state.Calls.Clear()
    Install-BuilderAzModule
    Assert-True (($state.Calls.Parameters.Name -join ',') -eq 'Az.Compute,Az.Network') 'Retry should reuse modules already installed'
    foreach ($call in $state.Calls) {
        Assert-True ($call.Provider -eq 'PSResourceGet' -and $call.Parameters.Scope -eq 'CurrentUser' -and $call.Parameters.Repository -eq 'PSGallery' -and $call.Parameters.TrustRepository -and -not $call.Parameters.Confirm) 'PSResourceGet should install for the current user from PSGallery without a console prompt'
    }
    $state.Calls.Clear()
    $state.Commands = @()
    Install-BuilderAzModule
    Assert-True ($state.Calls.Count -eq 0) 'A fully provisioned workstation needs no package manager'
    $state.Installed = @('Az.Resources','Az.Compute','Az.Network')
    Assert-Fails { Install-BuilderAzModule } 'needs Microsoft.PowerShell.PSResourceGet or PowerShellGet'
    $state.Commands = @('Install-Module')
    $state.Undiscoverable = 'Az.Accounts'
    Assert-Fails { Install-BuilderAzModule } 'Az.Accounts.*cannot find the module'
    $legacy = $state.Calls[0]
    Assert-True ($legacy.Provider -eq 'PowerShellGet' -and $legacy.Parameters.Name -eq 'Az.Accounts' -and $legacy.Parameters.Repository -eq 'PSGallery' -and $legacy.Parameters.Scope -eq 'CurrentUser' -and $legacy.Parameters.Force -and -not $legacy.Parameters.Confirm) 'PowerShellGet fallback uses the requested scope and avoids console prompts'
    $state.Undiscoverable = ''
    Install-BuilderAzModule
    Assert-True (@(Get-BuilderMissingAzModule).Count -eq 0) 'Legacy installation should satisfy discovery'
    Write-Output "PASS: $passed Az module setup checks (mock package managers)."
} finally { Remove-Module $module -Force }
