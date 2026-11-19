#Requires -Version 5.1

<#
.SYNOPSIS
    One-file preparation and test runbook for Test-GovernanceEngineFit.ps1.

.DESCRIPTION
    Collects all commands needed to test the AzureApiEngine integration:

      InstallPrerequisites -> install PowerShell 7.6 and, for a source build, .NET 10 SDK
      PrepareModule        -> validate a packaged module or build the bundled engine source
      SmokeTest            -> import the module and verify its lifecycle without authentication
      ReadOnly             -> run the fit script without activating a role
      ActivationWhatIf     -> show which PIM activation would be performed
      Activate             -> perform the PIM activation; requires -ApproveActivation

    The default stage is ReadOnly. The runbook never sends a governance invitation.
    The Activate stage changes only PIM role state.

    From Windows PowerShell 5.1, bootstrap with:

      powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
        .\governanceRelationships\Run-GovernanceEngineFit.ps1 `
        -Stage InstallPrerequisites

    Then continue in PowerShell 7.6:

      pwsh.exe -NoProfile -File `
        .\governanceRelationships\Run-GovernanceEngineFit.ps1 `
        -Stage ReadOnly `
        -GoverningTenantFqdn 'master.onmicrosoft.com' `
        -GovernedTenantFqdn 'member.onmicrosoft.com'

.PARAMETER Stage
    Runbook phase. The default ReadOnly stage performs interactive sign-in and read-only checks.

.PARAMETER EngineModulePath
    Optional path to AzureApiEngine.psd1, directory containing it, or installed module name.
    If omitted, the runbook publishes the bundled source into a generated LocalAppData folder.

.PARAMETER ModuleBuildDirectory
    Optional source-build output. For safety it must be below
    $env:LOCALAPPDATA\AzureApiEngine-Lab.

.PARAMETER GoverningTenantFqdn
    Governing tenant FQDN or GUID. Placeholder values are rejected by live stages.

.PARAMETER GovernedTenantFqdn
    One or more governed tenant FQDNs or GUIDs. Placeholder values are rejected by live stages.

.PARAMETER GoverningLoginHint
    Optional UPN to preselect for the governing-tenant sign-in.

.PARAMETER GovernedLoginHint
    Optional UPN to preselect for governed-tenant sign-ins.

.PARAMETER ApproveActivation
    Mandatory for -Stage Activate. The fit script still performs an all-tenant preflight first and sends no PIM
    write if any tenant fails consent, role, MFA or governance readiness. The switch is intentionally separate
    from the stage name.

.PARAMETER Diagnostic
    Enables the AzureApiEngine console observer in the fit script.

.EXAMPLE
    .\Run-GovernanceEngineFit.ps1 -Stage PrepareModule -RebuildModule

.EXAMPLE
    .\Run-GovernanceEngineFit.ps1 `
      -Stage ReadOnly `
      -GoverningTenantFqdn 'master.onmicrosoft.com' `
      -GovernedTenantFqdn 'member.onmicrosoft.com' `
      -GoverningLoginHint 'governance.admin@master.onmicrosoft.com' `
      -GovernedLoginHint 'governance.admin@member.onmicrosoft.com' `
      -Diagnostic

.EXAMPLE
    .\Run-GovernanceEngineFit.ps1 `
      -Stage ActivationWhatIf `
      -GoverningTenantFqdn 'master.onmicrosoft.com' `
      -GovernedTenantFqdn 'member.onmicrosoft.com' `
      -GoverningLoginHint 'governance.admin@master.onmicrosoft.com' `
      -GovernedLoginHint 'governance.admin@member.onmicrosoft.com' `
      -ActivationRole 'Tenant Governance Administrator'

.EXAMPLE
    .\Run-GovernanceEngineFit.ps1 `
      -Stage Activate `
      -ApproveActivation `
      -GoverningTenantFqdn 'master.onmicrosoft.com' `
      -GovernedTenantFqdn 'member.onmicrosoft.com' `
      -GoverningLoginHint 'governance.admin@master.onmicrosoft.com' `
      -GovernedLoginHint 'governance.admin@member.onmicrosoft.com' `
      -ActivationRole 'Tenant Governance Administrator'
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateSet(
        'InstallPrerequisites',
        'PrepareModule',
        'SmokeTest',
        'ReadOnly',
        'ActivationWhatIf',
        'Activate'
    )]
    [string] $Stage = 'ReadOnly',

    [Parameter()]
    [string] $RepositoryRoot = '',

    [Parameter()]
    [string] $EngineModulePath = '',

    [Parameter()]
    [string] $ModuleBuildDirectory = '',

    [Parameter()]
    [switch] $RebuildModule,

    [Parameter()]
    [string] $GoverningTenantFqdn = '<governing-tenant>.onmicrosoft.com',

    [Parameter()]
    [string[]] $GovernedTenantFqdn = @(
        '<governed-tenant>.onmicrosoft.com'
    ),

    [Parameter()]
    [string] $GoverningLoginHint = '',

    [Parameter()]
    [string] $GovernedLoginHint = '',

    [Parameter()]
    [ValidateSet(
        'Tenant Governance Administrator',
        'Global Administrator'
    )]
    [string] $ActivationRole = 'Tenant Governance Administrator',

    [Parameter()]
    [ValidateRange(15, 1440)]
    [int] $RoleActivationDurationMinutes = 60,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification =
        'Governance handshake AzureApiEngine evaluation',

    [Parameter()]
    [string] $ClientId = '',

    [Parameter()]
    [string] $TranscriptDirectory = '',

    [Parameter()]
    [switch] $Diagnostic,

    [Parameter()]
    [switch] $ApproveActivation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$script:RunbookConfiguration = [pscustomobject]@{
    Stage                          = $Stage
    RepositoryRoot                 = if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
        Split-Path -Parent $PSScriptRoot
    }
    else {
        $RepositoryRoot
    }
    EngineModulePath               = $EngineModulePath
    ModuleBuildDirectory           = $ModuleBuildDirectory
    RebuildModule                  = [bool] $RebuildModule
    GoverningTenantFqdn            = $GoverningTenantFqdn
    GovernedTenantFqdn             = $GovernedTenantFqdn
    GoverningLoginHint             = $GoverningLoginHint
    GovernedLoginHint              = $GovernedLoginHint
    ActivationRole                 = $ActivationRole
    RoleActivationDurationMinutes  = $RoleActivationDurationMinutes
    RoleActivationJustification    = $RoleActivationJustification
    ClientId                       = $ClientId
    TranscriptDirectory            = $TranscriptDirectory
    Diagnostic                     = [bool] $Diagnostic
    ApproveActivation              = [bool] $ApproveActivation
}

function Test-WindowsHost {
    return $env:OS -eq 'Windows_NT'
}

function Initialize-RunbookExecutionPolicy {
    if (-not (Test-WindowsHost)) {
        return
    }

    $scriptsToUnblock = @(
        $PSCommandPath
        (Join-Path $PSScriptRoot 'Test-GovernanceEngineFit.ps1')
    )

    foreach ($scriptPath in $scriptsToUnblock) {
        if (Test-Path -LiteralPath $scriptPath -PathType Leaf) {
            Unblock-File -LiteralPath $scriptPath -ErrorAction Stop
        }
    }

    try {
        Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
        Write-Information 'Execution policy: Process = RemoteSigned.'
    }
    catch {
        throw (
            'The process execution policy could not be set. Start PowerShell with ' +
            "-ExecutionPolicy Bypass or unblock the repository files first. $($_.Exception.Message)"
        )
    }
}

function Get-PwshExecutable {
    $command = Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue

    if ($null -ne $command) {
        return [string] $command.Source
    }

    $candidate = if ($env:ProgramFiles) {
        Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    }
    else {
        $null
    }

    if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        return $candidate
    }

    return $null
}

function Invoke-NativeChecked {
    param(
        [Parameter(Mandatory)]
        [string] $FilePath,

        [Parameter()]
        [AllowEmptyCollection()]
        [string[]] $ArgumentList = @(),

        [Parameter(Mandatory)]
        [string] $Description
    )

    Write-Information ('{0}: {1} {2}' -f $Description, $FilePath, ($ArgumentList -join ' '))
    & $FilePath @ArgumentList
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw ('{0} failed with exit code {1}.' -f $Description, $exitCode)
    }
}

function Test-PowerShellMinimumVersion {
    param(
        [Parameter(Mandatory)]
        [version] $MinimumVersion
    )

    return $PSVersionTable.PSVersion -ge $MinimumVersion
}

function Get-PowerShell7Version {
    $pwshPath = Get-PwshExecutable

    if (-not $pwshPath) {
        return $null
    }

    $versionText = @(
        & $pwshPath -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
    ) -join ''
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "PowerShell version detection failed with exit code $exitCode."
    }

    $version = [version]::new()

    if (-not [version]::TryParse($versionText.Trim(), [ref] $version)) {
        throw "The PowerShell version '$versionText' could not be parsed."
    }

    return [pscustomobject]@{
        Path    = $pwshPath
        Version = $version
    }
}

function Test-DotNet10Sdk {
    $dotnet = Get-Command -Name 'dotnet' -ErrorAction SilentlyContinue

    if ($null -eq $dotnet) {
        return $false
    }

    $sdkLines = @(& $dotnet.Source --list-sdks)
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "dotnet --list-sdks failed with exit code $exitCode."
    }

    return [bool] (@($sdkLines | Where-Object { $_ -match '^\s*10\.' }).Count -gt 0)
}

function Install-RunbookPrerequisite {
    if (-not (Test-WindowsHost)) {
        throw 'Prerequisite installation in this runbook supports Windows. Install PowerShell 7.6 and .NET 10 SDK using the platform package manager.'
    }

    $winget = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue

    if ($null -eq $winget) {
        throw 'winget.exe was not found. Install App Installer first, then rerun -Stage InstallPrerequisites.'
    }

    $commonArguments = @(
        '--exact'
        '--source'
        'winget'
        '--accept-package-agreements'
        '--accept-source-agreements'
        '--disable-interactivity'
    )

    $installedPowerShell = Get-PowerShell7Version

    if ($null -eq $installedPowerShell -or $installedPowerShell.Version -lt [version] '7.6') {
        $verb = if ($null -eq $installedPowerShell) { 'install' } else { 'upgrade' }
        $null = Invoke-NativeChecked `
            -FilePath $winget.Source `
            -ArgumentList (@(
                $verb
                '--id'
                'Microsoft.PowerShell'
            ) + $commonArguments) `
            -Description 'Installing or upgrading PowerShell 7.6'
    }
    else {
        Write-Information "PowerShell $($installedPowerShell.Version) is already available."
    }

    if (
        [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.EngineModulePath) -and
        -not (Test-DotNet10Sdk)
    ) {
        $null = Invoke-NativeChecked `
            -FilePath $winget.Source `
            -ArgumentList (@(
                'install'
                '--id'
                'Microsoft.DotNet.SDK.10'
            ) + $commonArguments) `
            -Description 'Installing .NET 10 SDK'
    }
    elseif ([string]::IsNullOrWhiteSpace($script:RunbookConfiguration.EngineModulePath)) {
        Write-Information 'A .NET 10 SDK is already available.'
    }
    else {
        Write-Information 'Skipping .NET 10 SDK installation because -EngineModulePath was supplied.'
    }

    $availablePowerShell = Get-PowerShell7Version

    if ($null -eq $availablePowerShell -or $availablePowerShell.Version -lt [version] '7.6') {
        throw 'PowerShell 7.6 is still unavailable. Open a new console and rerun the prerequisite check.'
    }

    Write-Information "PowerShell 7.6 is ready at '$($availablePowerShell.Path)'."
    Write-Information (
        "Continue with: `& '$($availablePowerShell.Path)' -NoProfile -File " +
        "'$PSCommandPath' -Stage PrepareModule"
    )
}

function Confirm-RunbookPowerShell {
    if (Test-PowerShellMinimumVersion -MinimumVersion ([version] '7.6')) {
        return
    }

    $pwshPath = Get-PwshExecutable
    $hint = if ($pwshPath) {
        "& '$pwshPath' -NoProfile -File '$PSCommandPath' -Stage $($script:RunbookConfiguration.Stage)"
    }
    else {
        "powershell.exe -NoProfile -ExecutionPolicy Bypass -File '$PSCommandPath' -Stage InstallPrerequisites"
    }

    throw (
        "PowerShell 7.6 or newer is required for the " +
        "'$($script:RunbookConfiguration.Stage)' stage. Run: $hint"
    )
}

function Resolve-RunbookPath {
    $resolvedRepository = [System.IO.Path]::GetFullPath(
        $script:RunbookConfiguration.RepositoryRoot
    )
    $fitScript = Join-Path $resolvedRepository 'governanceRelationships\Test-GovernanceEngineFit.ps1'
    $engineRoot = Join-Path $resolvedRepository 'azureapiengine-main@39321808e97'
    $engineProject = Join-Path $engineRoot 'src\AzureApiEngine\AzureApiEngine.csproj'
    $moduleSource = Join-Path $engineRoot 'ps\AzureApiEngine'

    $requiredPaths = @($resolvedRepository, $fitScript)

    if ([string]::IsNullOrWhiteSpace($script:RunbookConfiguration.EngineModulePath)) {
        $requiredPaths += @($engineRoot, $engineProject, $moduleSource)
    }

    foreach ($requiredPath in $requiredPaths) {
        if (-not (Test-Path -LiteralPath $requiredPath)) {
            throw "Required path does not exist: $requiredPath"
        }
    }

    $localAppData = [Environment]::GetFolderPath('LocalApplicationData')

    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        throw 'The LocalApplicationData folder could not be resolved.'
    }

    $defaultBuildDirectory = Join-Path $localAppData 'AzureApiEngine-Lab\1.0.0'
    $effectiveBuildDirectory = if (
        [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.ModuleBuildDirectory)
    ) {
        $defaultBuildDirectory
    }
    else {
        $script:RunbookConfiguration.ModuleBuildDirectory
    }

    $defaultTranscriptDirectory = Join-Path $localAppData 'AzureApiEngine-Lab\Transcripts'
    $effectiveTranscriptDirectory = if (
        [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.TranscriptDirectory)
    ) {
        $defaultTranscriptDirectory
    }
    else {
        $script:RunbookConfiguration.TranscriptDirectory
    }
    $moduleBuildPointer = Join-Path $localAppData 'AzureApiEngine-Lab\latest-module.txt'

    return [pscustomobject]@{
        RepositoryRoot       = $resolvedRepository
        FitScript            = $fitScript
        EngineRoot           = $engineRoot
        EngineProject        = $engineProject
        ModuleSource         = $moduleSource
        ModuleBuildDirectory = [System.IO.Path]::GetFullPath($effectiveBuildDirectory)
        ModuleBuildPointer   = [System.IO.Path]::GetFullPath($moduleBuildPointer)
        TranscriptDirectory  = [System.IO.Path]::GetFullPath($effectiveTranscriptDirectory)
    }
}

function Confirm-SafeModuleBuildDirectory {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $localAppData = [System.IO.Path]::GetFullPath(
        [Environment]::GetFolderPath('LocalApplicationData')
    ).TrimEnd([char[]] @('\', '/'))
    $allowedRoot = [System.IO.Path]::GetFullPath(
        (Join-Path $localAppData 'AzureApiEngine-Lab')
    ).TrimEnd([char[]] @('\', '/'))
    $candidate = [System.IO.Path]::GetFullPath($Path).TrimEnd([char[]] @('\', '/'))
    $separator = [System.IO.Path]::DirectorySeparatorChar

    if (
        -not [string]::Equals($candidate, $allowedRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
        -not $candidate.StartsWith(
            $allowedRoot + $separator,
            [System.StringComparison]::OrdinalIgnoreCase
        )
    ) {
        throw (
            "The source-build output must be below '$allowedRoot'. " +
            'For another module folder, use -EngineModulePath instead.'
        )
    }
}

function Resolve-RequiredModuleManifest {
    param(
        [Parameter(Mandatory)]
        [string] $ModuleReference
    )

    if (Test-Path -LiteralPath $ModuleReference) {
        $item = Get-Item -LiteralPath $ModuleReference

        if ($item.PSIsContainer) {
            $manifest = Join-Path $item.FullName 'AzureApiEngine.psd1'
        }
        else {
            $manifest = $item.FullName
        }

        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
            throw "AzureApiEngine.psd1 was not found at '$manifest'."
        }

        return [System.IO.Path]::GetFullPath($manifest)
    }

    $availableModule = Get-Module -ListAvailable -Name $ModuleReference |
        Sort-Object Version -Descending |
        Select-Object -First 1

    if ($null -eq $availableModule) {
        throw (
            "AzureApiEngine module reference '$ModuleReference' does not exist as a path " +
            'or an installed module name.'
        )
    }

    return [System.IO.Path]::GetFullPath($availableModule.Path)
}

function Confirm-EngineModuleContent {
    param(
        [Parameter(Mandatory)]
        [string] $ManifestPath
    )

    $moduleDirectory = Split-Path -Parent $ManifestPath
    $requiredFiles = @(
        'AzureApiEngine.psd1'
        'AzureApiEngine.dll'
        'Microsoft.Identity.Client.dll'
        'Microsoft.IdentityModel.Abstractions.dll'
        'AzureApiEngine.types.ps1xml'
        'AzureApiEngine.format.ps1xml'
    )
    $missingFiles = @(
        $requiredFiles | Where-Object {
            -not (Test-Path -LiteralPath (Join-Path $moduleDirectory $_) -PathType Leaf)
        }
    )

    if ($missingFiles.Count -gt 0) {
        throw (
            "The module folder '$moduleDirectory' is incomplete. Missing: " +
            ($missingFiles -join ', ')
        )
    }

    if (Test-WindowsHost) {
        Get-ChildItem -LiteralPath $moduleDirectory -Recurse -File |
            Unblock-File
    }
}

function Publish-EngineModule {
    param(
        [Parameter(Mandatory)]
        [object] $Paths
    )

    if (-not (Test-DotNet10Sdk)) {
        throw (
            'A .NET 10 SDK is required for a source build. Run this first: ' +
            "& pwsh -NoProfile -File '$PSCommandPath' -Stage InstallPrerequisites"
        )
    }

    Confirm-SafeModuleBuildDirectory -Path $Paths.ModuleBuildDirectory

    if (Test-Path -LiteralPath $Paths.ModuleBuildDirectory) {
        try {
            Remove-Item -LiteralPath $Paths.ModuleBuildDirectory -Recurse -Force -ErrorAction Stop
        }
        catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            $newDirectoryName = '{0}-{1}' -f (
                Split-Path -Leaf $Paths.ModuleBuildDirectory
            ), (Get-Date -Format 'yyyyMMdd-HHmmss-ffff')
            $Paths.ModuleBuildDirectory = Join-Path `
                (Split-Path -Parent $Paths.ModuleBuildDirectory) `
                $newDirectoryName
            Confirm-SafeModuleBuildDirectory -Path $Paths.ModuleBuildDirectory
            Write-Warning (
                'The previous module is loaded and locked. Publishing the updated engine to ' +
                "'$($Paths.ModuleBuildDirectory)' instead."
            )
        }
    }

    New-Item -ItemType Directory -Path $Paths.ModuleBuildDirectory -Force |
        Out-Null

    $publishArguments = @(
        'publish'
        $Paths.EngineProject
        '--configuration'
        'Release'
        '--framework'
        'net10.0'
        '--output'
        $Paths.ModuleBuildDirectory
    )

    $null = Invoke-NativeChecked `
        -FilePath (Get-Command 'dotnet' -ErrorAction Stop).Source `
        -ArgumentList $publishArguments `
        -Description 'Publishing AzureApiEngine'

    Copy-Item `
        -Path (Join-Path $Paths.ModuleSource '*') `
        -Destination $Paths.ModuleBuildDirectory `
        -Recurse `
        -Force

    $manifestPath = Join-Path $Paths.ModuleBuildDirectory 'AzureApiEngine.psd1'
    Confirm-EngineModuleContent -ManifestPath $manifestPath
    New-Item -ItemType Directory -Path (Split-Path -Parent $Paths.ModuleBuildPointer) -Force |
        Out-Null
    Set-Content -LiteralPath $Paths.ModuleBuildPointer -Value $manifestPath -Encoding utf8

    return [System.IO.Path]::GetFullPath($manifestPath)
}

function Resolve-EngineModuleManifest {
    param(
        [Parameter(Mandatory)]
        [object] $Paths
    )

    if (-not [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.EngineModulePath)) {
        $manifest = Resolve-RequiredModuleManifest `
            -ModuleReference $script:RunbookConfiguration.EngineModulePath
        Confirm-EngineModuleContent -ManifestPath $manifest
        return $manifest
    }

    if (
        -not $script:RunbookConfiguration.RebuildModule -and
        (Test-Path -LiteralPath $Paths.ModuleBuildPointer -PathType Leaf)
    ) {
        $rememberedManifest = [string] (Get-Content -LiteralPath $Paths.ModuleBuildPointer -Raw)
        $rememberedManifest = $rememberedManifest.Trim()

        if (Test-Path -LiteralPath $rememberedManifest -PathType Leaf) {
            try {
                Confirm-EngineModuleContent -ManifestPath $rememberedManifest
                return [System.IO.Path]::GetFullPath($rememberedManifest)
            }
            catch {
                Write-Warning (
                    "Ignoring the remembered module path '$rememberedManifest': " +
                    $_.Exception.Message
                )
            }
        }
    }

    $manifest = Join-Path $Paths.ModuleBuildDirectory 'AzureApiEngine.psd1'

    if ($script:RunbookConfiguration.RebuildModule -or
        $script:RunbookConfiguration.Stage -eq 'PrepareModule' -or
        -not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        return Publish-EngineModule -Paths $Paths
    }

    try {
        Confirm-EngineModuleContent -ManifestPath $manifest
    }
    catch {
        return Publish-EngineModule -Paths $Paths
    }

    return [System.IO.Path]::GetFullPath($manifest)
}

function Import-EngineModuleForRunbook {
    param(
        [Parameter(Mandatory)]
        [string] $ManifestPath
    )

    $expectedAssemblyPath = [System.IO.Path]::GetFullPath(
        (Join-Path (Split-Path -Parent $ManifestPath) 'AzureApiEngine.dll')
    )
    $loadedEngineAssemblies = @(
        [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object {
            -not $_.IsDynamic -and
            $_.GetName().Name -eq 'AzureApiEngine'
        }
    )

    foreach ($loadedAssembly in $loadedEngineAssemblies) {
        $actualAssemblyPath = [System.IO.Path]::GetFullPath(
            $loadedAssembly.Location
        )

        if (
            -not [string]::Equals(
                $expectedAssemblyPath,
                $actualAssemblyPath,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        ) {
            throw (
                'A different AzureApiEngine.dll is already loaded in this PowerShell process. ' +
                "Expected '$expectedAssemblyPath', but PowerShell is using '$actualAssemblyPath'. " +
                'Start a fresh pwsh.exe process and invoke the runbook there; .NET cannot unload the old assembly.'
            )
        }
    }

    Remove-Module -Name 'AzureApiEngine' -Force -ErrorAction SilentlyContinue
    Import-Module -Name $ManifestPath -Force -ErrorAction Stop

    $module = Get-Module -Name 'AzureApiEngine' | Select-Object -First 1

    if ($null -eq $module) {
        throw "AzureApiEngine did not load from '$ManifestPath'."
    }

    $engineType = [System.Management.Automation.PSTypeName] 'AzureApiEngine.AzureApiEngine'

    if ($null -ne $engineType.Type) {
        $actualAssemblyPath = [System.IO.Path]::GetFullPath(
            $engineType.Type.Assembly.Location
        )

        if (
            -not [string]::Equals(
                $expectedAssemblyPath,
                $actualAssemblyPath,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        ) {
            throw (
                'A different AzureApiEngine.dll is already loaded in this PowerShell process. ' +
                "Expected '$expectedAssemblyPath', but PowerShell is using '$actualAssemblyPath'. " +
                'Start a fresh pwsh.exe process before preparing or running the fit test.'
            )
        }
    }

    $requiredCommands = @(
        'New-AzureApiEngine'
        'Start-AzureApiEngine'
        'Stop-AzureApiEngine'
        'Remove-AzureApiEngine'
        'Connect-AzureApiEngine'
        'Invoke-AzureApiRequest'
        'Add-AzureApiRequest'
        'Get-AzureApiResult'
        'Resolve-AzureTenantId'
    )
    $missingCommands = @(
        $requiredCommands | Where-Object {
            $null -eq (Get-Command -Name $_ -Module 'AzureApiEngine' -ErrorAction SilentlyContinue)
        }
    )

    if ($missingCommands.Count -gt 0) {
        throw (
            'The imported engine is missing required cmdlets: ' +
            ($missingCommands -join ', ')
        )
    }

    Write-Information "Imported AzureApiEngine $($module.Version) from '$($module.Path)'."
    return $module
}

function Confirm-RunbookTenantValue {
    $allTenants = @($script:RunbookConfiguration.GoverningTenantFqdn) +
        @($script:RunbookConfiguration.GovernedTenantFqdn)
    $invalidTenants = @(
        $allTenants | Where-Object {
            [string]::IsNullOrWhiteSpace([string] $_) -or
            ([string] $_) -match '[<>]'
        }
    )

    if ($invalidTenants.Count -gt 0) {
        throw (
            'Replace all tenant placeholders before a live stage. Invalid values: ' +
            ($invalidTenants -join ', ')
        )
    }

    if (@($script:RunbookConfiguration.GovernedTenantFqdn).Count -eq 0) {
        throw 'At least one governed tenant is required.'
    }
}

function Invoke-EngineSmokeTest {
    Write-Information 'Exported engine cmdlets:'
    Get-Command -Module 'AzureApiEngine' |
        Sort-Object Name |
        Select-Object Name |
        Format-Table -AutoSize

    if (
        -not [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.GoverningTenantFqdn) -and
        $script:RunbookConfiguration.GoverningTenantFqdn -notmatch '[<>]'
    ) {
        Write-Information (
            "Resolving governing tenant " +
            "'$($script:RunbookConfiguration.GoverningTenantFqdn)'..."
        )
        $governingTenantId = Resolve-AzureTenantId `
            -Tenant $script:RunbookConfiguration.GoverningTenantFqdn `
            -TimeoutSeconds 20
        Write-Information "Governing tenant ID: $governingTenantId"
    }
    else {
        Write-Information 'Tenant resolution smoke test skipped because the tenant value is still a placeholder.'
    }

    $engine = $null
    $started = $false

    try {
        $engine = New-AzureApiEngine `
            -DisableBatch `
            -ValueFlattening Flatten `
            -Concurrency 2
        Start-AzureApiEngine -Engine $engine
        $started = $true

        $status = Get-AzureApiEngineStatus -Engine $engine
        Write-Information 'Engine lifecycle smoke test passed.'
        $status | Format-List
    }
    finally {
        if ($started) {
            Stop-AzureApiEngine -Engine $engine -TimeoutSeconds 30
        }

        if ($null -ne $engine) {
            Remove-AzureApiEngine -Engine $engine
        }
    }
}

function Invoke-FitScriptStage {
    param(
        [Parameter(Mandatory)]
        [object] $Paths,

        [Parameter(Mandatory)]
        [string] $ManifestPath
    )

    Confirm-RunbookTenantValue

    if (
        $script:RunbookConfiguration.Stage -eq 'Activate' -and
        -not $script:RunbookConfiguration.ApproveActivation
    ) {
        throw (
            'The Activate stage can change PIM role state. Review the ActivationWhatIf stage first, ' +
            'then repeat with -Stage Activate -ApproveActivation.'
        )
    }

    New-Item -ItemType Directory -Path $Paths.TranscriptDirectory -Force |
        Out-Null
    $transcriptPath = Join-Path `
        $Paths.TranscriptDirectory `
        ("GovernanceEngineFit-{0}-{1}.txt" -f
            $script:RunbookConfiguration.Stage,
            (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $fitArguments = @{
        GoverningTenantFqdn           = $script:RunbookConfiguration.GoverningTenantFqdn
        GovernedTenantFqdn            = $script:RunbookConfiguration.GovernedTenantFqdn
        GoverningLoginHint            = $script:RunbookConfiguration.GoverningLoginHint
        GovernedLoginHint             = $script:RunbookConfiguration.GovernedLoginHint
        ActivationRole                = $script:RunbookConfiguration.ActivationRole
        RoleActivationDurationMinutes = $script:RunbookConfiguration.RoleActivationDurationMinutes
        RoleActivationJustification   = $script:RunbookConfiguration.RoleActivationJustification
        EngineModulePath              = $ManifestPath
        ClientId                      = $script:RunbookConfiguration.ClientId
        Diagnostic                    = $script:RunbookConfiguration.Diagnostic
    }

    switch ($script:RunbookConfiguration.Stage) {
        'ReadOnly' {
            Write-Information 'Running the read-only fit test. PIM activation is disabled.'
        }
        'ActivationWhatIf' {
            $fitArguments['Activate'] = $true
            $fitArguments['WhatIf'] = $true
            Write-Information 'Running the PIM activation WhatIf. No activation will be sent.'
        }
        'Activate' {
            $fitArguments['Activate'] = $true
            Write-Warning (
                "PIM activation is enabled for " +
                "'$($script:RunbookConfiguration.ActivationRole)' " +
                'in the configured tenants.'
            )
        }
    }

    Write-Information "Transcript: $transcriptPath"
    Start-Transcript -LiteralPath $transcriptPath -Force |
        Out-Null

    try {
        & $Paths.FitScript @fitArguments
    }
    finally {
        Stop-Transcript |
            Out-Null
    }

    Write-Information "Fit test completed. Transcript saved at '$transcriptPath'."
}

Initialize-RunbookExecutionPolicy

if ($script:RunbookConfiguration.Stage -eq 'InstallPrerequisites') {
    Install-RunbookPrerequisite
    return
}

Confirm-RunbookPowerShell
$paths = Resolve-RunbookPath

if (
    -not (Test-DotNet10Sdk) -and
    [string]::IsNullOrWhiteSpace($script:RunbookConfiguration.EngineModulePath)
) {
    throw (
        'A .NET 10 SDK is not available for the source-build path. Run: ' +
        "& pwsh -NoProfile -File '$PSCommandPath' -Stage InstallPrerequisites"
    )
}

$manifestPath = Resolve-EngineModuleManifest -Paths $paths
$null = Import-EngineModuleForRunbook -ManifestPath $manifestPath
Write-Information "Prepared module manifest: $manifestPath"

switch ($script:RunbookConfiguration.Stage) {
    'PrepareModule' {
        Write-Information (
            "Module preparation is complete. Continue with -Stage SmokeTest or -Stage ReadOnly."
        )
        return
    }
    'SmokeTest' {
        Invoke-EngineSmokeTest
        return
    }
    default {
        Invoke-EngineSmokeTest
        Invoke-FitScriptStage -Paths $paths -ManifestPath $manifestPath
    }
}
