#Requires -Version 7.6

<#
.SYNOPSIS
    Führt für ausgewählte konfigurierte Member ausschließlich den initialen Governance-Drei-Wege-Handshake aus.

.DESCRIPTION
    Dieses fokussierte Operator-Skript ersetzt die automatische Reconciliation-Kopplung von Menüpunkt [1]. Es ermittelt
    oder revalidiert zuerst, ob eine aktive Governance-Beziehung besteht. In diesem Fall gibt es AlreadyOnboarded ohne
    Member-Anmeldung und ohne Mutation zurück. Nur Member ohne aktive Beziehung werden über Einladung, Initial-Requests,
    explizite Member-Annahme und Master-Verifikation behandelt. Bereits vorhandene Initial-Requests werden
    wiederverwendet; fehlende Templates eines bereits onboardeten Members gehören ausdrücklich zur Beziehungspflege.
    Der Skriptpfad ruft weder Invoke-MemberPhase2, Get-ReconciliationPlan noch Termination auf.

.PARAMETER GoverningTenantFqdn
    Primärer FQDN oder kanonische Tenant-GUID von Master001.

.PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json oder zum gleichnamigen Konfigurationsverzeichnis.

.PARAMETER GovernedTenantFqdn
    Optionale konfigurierte Member-FQDNs. Ohne Angabe verarbeitet der direkte Aufruf alle konfigurierten Member; im
    interaktiven Toolkit erfolgt die Auswahl vorher aus der Kandidatenliste.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten AzureApiEngine-Modulordner.

.PARAMETER RoleActivationDurationHours
    Optionale PIM-Dauer in ganzen Stunden für die neue fokussierte Schnittstelle; wird ausschließlich bei Bedarf in
    Minuten überführt.

.PARAMETER RoleActivationDurationMinutes
    Bestehende interne Parameterform in Minuten für Launcher-Kompatibilität.

.PARAMETER RenewExpiringRole
    Erlaubt die bestehende Erneuerung bald ablaufender PIM-Zuweisungen.

.PARAMETER RoleActivationTimeoutSeconds
    Fachspezifisches Timeout in Sekunden für PIM, Propagation und Verifikation.

.PARAMETER TimeoutMinutes
    Bestehende gemeinsame Launcher-Parameterform in Minuten.

.PARAMETER PimJustification
    PIM-Begründung der fokussierten Onboarding-Schnittstelle.

.PARAMETER RoleActivationJustification
    Bestehende Launcher-Parameterform der PIM-Begründung.

.PARAMETER PimTicketNumber
    Optionale PIM-Ticketnummer der fokussierten Schnittstelle.

.PARAMETER RoleActivationTicketNumber
    Bestehende Launcher-Parameterform der PIM-Ticketnummer.

.PARAMETER PimTicketSystem
    Optionales PIM-Ticketsystem der fokussierten Schnittstelle.

.PARAMETER RoleActivationTicketSystem
    Bestehende Launcher-Parameterform des PIM-Ticketsystems.

.PARAMETER LogPath
    Optionaler UTF-8-Klartext-Protokollpfad.

.PARAMETER Diagnostic
    Aktiviert sichere Diagnosetailzeilen ohne Tokeninhalt.

.OUTPUTS
    Ein onboarding-spezifisches PSCustomObject je ausgewähltem Member mit MemberName, MemberTenantFqdn, MemberTenantId,
    Status, Einladungs-, Request-, Verifikations- und Laufzeitfeldern sowie Error und Diagnostics.

.NOTES
    Verwendet ausschließlich den bestehenden AzureApiEngine-, PIM-, MemberSession-, Invoke-Graph- und
    Confirm-/ShouldProcess-Pfad. Tenantkontexte bleiben isoliert; Master/GDAP ist in einem Member nur bei gültiger
    Ziel-Tenant-Authentifizierung zulässig. Das Skript verwendet keinen Read-Host und fragt Menüauswahl nie selbst ab.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [string] $GoverningTenantFqdn = '',

    [string] $ConfigurationPath = '',

    [string[]] $GovernedTenantFqdn = @(),

    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [ValidateRange(1, 8)]
    [int] $RoleActivationDurationHours,

    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [switch] $RenewExpiringRole,

    [int] $RoleActivationTimeoutSeconds,

    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [ValidateNotNullOrEmpty()]
    [string] $PimJustification = 'Governance-Toolkit: Initial-Onboarding der Member-Tenants',

    [string] $RoleActivationJustification = '',

    [string] $PimTicketNumber = '',

    [string] $RoleActivationTicketNumber = '',

    [string] $PimTicketSystem = '',

    [string] $RoleActivationTicketSystem = '',

    [string] $LogPath = '',

    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Gemeinsame, live-validierte Authentifizierungs-, PIM- und Graph-Bausteine laden
# ---------------------------------------------------------------------------

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @('Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1', 'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1')) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

# ---------------------------------------------------------------------------
# Kompatibilitätsparameter auf den einzigen vorhandenen PIM- und Timeoutpfad normalisieren
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic
$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn
$suggestedConfiguration = Resolve-ToolkitDefaultConfigurationPath -MasterFqdn $GoverningTenantFqdn -CurrentPath $ConfigurationPath
$ConfigurationPath = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigurationPath -DefaultValue $suggestedConfiguration
$ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
$null = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn

# Unbekannte FQDNs werden vor AzureApiEngine und vor jeder Schreiboperation gegen die Konfiguration geprüft.
$targetMembers = @(
    Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
)
$resolvedDurationMinutes = $null

if ($PSBoundParameters.ContainsKey('RoleActivationDurationHours')) {
    $resolvedDurationMinutes = $RoleActivationDurationHours * 60
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    if ($null -ne $resolvedDurationMinutes -and $resolvedDurationMinutes -ne $RoleActivationDurationMinutes) {
        throw 'RoleActivationDurationHours und RoleActivationDurationMinutes widersprechen sich.'
    }

    $resolvedDurationMinutes = $RoleActivationDurationMinutes
}

if ($PSBoundParameters.ContainsKey('RoleActivationTimeoutSeconds')) {
    if ($RoleActivationTimeoutSeconds -lt 1 -or $RoleActivationTimeoutSeconds -gt 14400) {
        throw 'RoleActivationTimeoutSeconds muss zwischen 1 und 14400 Sekunden liegen.'
    }

    $effectiveTimeoutSeconds = $RoleActivationTimeoutSeconds
    $masterTimeoutMinutes = [Math]::Max(1, [Math]::Ceiling($RoleActivationTimeoutSeconds / 60.0))
}
else {
    $effectiveTimeoutSeconds = $TimeoutMinutes * 60
    $masterTimeoutMinutes = $TimeoutMinutes
}

$resolvedPimJustification = if ([string]::IsNullOrWhiteSpace($RoleActivationJustification)) {
    $PimJustification
}
else {
    $RoleActivationJustification
}
$resolvedPimTicketNumber = if ([string]::IsNullOrWhiteSpace($RoleActivationTicketNumber)) {
    $PimTicketNumber
}
else {
    $RoleActivationTicketNumber
}
$resolvedPimTicketSystem = if ([string]::IsNullOrWhiteSpace($RoleActivationTicketSystem)) {
    $PimTicketSystem
}
else {
    $RoleActivationTicketSystem
}

# ---------------------------------------------------------------------------
# Bestehenden Master-Rahmen verwenden und nur den Initial-Onboarding-Batch ausführen
# ---------------------------------------------------------------------------

$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Konfigurierte Member initial onboarden'
    RoleActivationJustification = $resolvedPimJustification
    RoleActivationTicketNumber  = $resolvedPimTicketNumber
    RoleActivationTicketSystem  = $resolvedPimTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = [int] $masterTimeoutMinutes
    Operation                   = {
        param($masterSession, $engine)

        $batchParameters = @{
            MasterSession               = $masterSession
            Engine                      = $engine
            GoverningTenantFqdn         = $GoverningTenantFqdn
            ConfigurationPath           = $ConfigurationPath
            GovernedTenantFqdn          = $targetMembers
            RoleActivationJustification = $resolvedPimJustification
            RoleActivationTicketNumber  = $resolvedPimTicketNumber
            RoleActivationTicketSystem  = $resolvedPimTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
            TimeoutSeconds              = [int] $effectiveTimeoutSeconds
        }

        if ($null -ne $resolvedDurationMinutes) {
            $batchParameters.RoleActivationDurationMinutes = [int] $resolvedDurationMinutes
        }

        @(Invoke-GovernanceTenantOnboardingBatch @batchParameters)
    }
}

if ($null -ne $resolvedDurationMinutes) {
    $operationParameters.RoleActivationDurationMinutes = [int] $resolvedDurationMinutes
}

$onboardingResults = @(Invoke-MasterGovernanceOperation @operationParameters)

# Direkte Aufrufe zeigen die fokussierte Übersicht selbst; das interaktive Toolkit zeigt den gemeinsamen Abschlussblock.
if ($null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn)) {
    Write-GovernanceOnboardingResultSummary -Result $onboardingResults -MemberOrder $targetMembers
}

$onboardingResults

if (
    $null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn) -and
    @($onboardingResults | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0
) {
    exit 1
}
