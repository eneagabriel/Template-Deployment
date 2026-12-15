#Requires -Version 7.6

<#
.SYNOPSIS
    Vergleicht rein lesend die verwalteten Policy Templates in Master001 mit aktiven Beziehungen und offenen Requests.

.DESCRIPTION
    Dieses Discovery-Skript (sichtbare Option [4] im Governance Relationship Toolkit) initialisiert die AzureApiEngine,
    authentifiziert automatisch an Master001, liest die Konfigurationsdatei governanceRelationships.json sowie über
    Microsoft Graph v1.0 die Templates, aktiven Beziehungen und offenen Requests und berechnet den Soll-Ist-Abgleich
    (Current, Stale, Missing, PendingRequest, EmptyTemplate, Orphan, Empty und OtherGroup) je Member-Tenant. Es führt
    keine Schreiboperationen und keine Member-Anmeldung aus.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Optionale Eingrenzung auf einen oder mehrere Member-FQDNs aus der Konfigurationsdatei.

.PARAMETER ConfigurationPath
    Pfad zur Konfigurationsdatei governanceRelationships.json des Masters.

.PARAMETER AssessmentContract
    Aktiviert den finalen sichtbaren Vergleichsvertrag mit AssessmentState, orthogonalen Beziehungs-/Requestzuständen,
    Batch-Caching und sicherer Assignment-Datenbewertung. Historische direkte Aufrufe ohne Schalter behalten ihr bisheriges
    Reconciliation-Schema und ihre Rendering-Semantik.

.PARAMETER PrefetchedRelationship
    Interner, bereits im aktiven Master-Kontext gelesener Beziehungsbestand des sichtbaren Menühandlers. Dadurch wird die
    Beziehungssammlung nicht für Eligibility und Klassifikation erneut gelesen. Direkte Aufrufe lassen den Wert leer.

.PARAMETER PrefetchedMember
    Interne, bereits aus der Konfiguration gelesene und auf kanonische Tenant-IDs aufgelöste Member-Metadaten des
    sichtbaren Menühandlers. Direkte Aufrufe lassen den Wert leer.

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.

.PARAMETER RoleActivationJustification
    Begründungstext für eine eventuell erforderliche PIM-Selbstaktivierung in Master001.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für PIM in Master001.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für PIM in Master001.

.PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Rolle in Master001.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) für PIM-Wartezeiten.

.PARAMETER LogPath
    Optionaler Pfad einer UTF-8-Klartext-Protokolldatei.

.PARAMETER Diagnostic
    Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an.

.OUTPUTS
    PSCustomObject je Member mit dem bestehenden legacy Vergleichsschema. Mit -AssessmentContract werden zusätzlich
    AssessmentState, MaintenanceEligible, Counts, Assessments, Diagnostics, StartedAt, CompletedAt und Duration ausgegeben.
    Vor der Pipeline-Ausgabe wird im direkten Aufruf die dem gewählten Vertrag entsprechende Übersicht angezeigt.

.NOTES
    Rein lesende Master001-Operation ohne Member-Anmeldung. Direkte Aufrufe verwenden die enge Vergleichsberechtigung;
    ohne -AssessmentContract bleibt der historische direkte -Action-5-Vertrag erhalten.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [string[]] $GovernedTenantFqdn = @(),

    [Parameter()]
    [string] $ConfigurationPath = '',

    [Parameter()]
    [switch] $AssessmentContract,

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]] $PrefetchedRelationship = @(),

    [Parameter()]
    [bool] $RelationshipInventoryComplete = $false,

    [Parameter()]
    [string] $RelationshipInventoryIssue = '',

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]] $PrefetchedMember = @(),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(120, 120)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Templates und Beziehungen vergleichen',

    [Parameter()]
    [string] $RoleActivationTicketNumber = '',

    [Parameter()]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [switch] $RenewExpiringRole,

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = '',

    [Parameter()]
    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Gemeinsame Module des Governance Relationship Toolkits laden
# ---------------------------------------------------------------------------

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
foreach ($moduleFile in @('Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1', 'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1')) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

# ---------------------------------------------------------------------------
# Konfiguration vorab prüfen und rein lesenden Abgleich in Master001 starten
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn

$defaultConfigPath = Join-Path -Path $PSScriptRoot -ChildPath (Join-Path -Path $GoverningTenantFqdn -ChildPath 'governanceRelationships.json')
$suggestedConfig = if (Test-Path -LiteralPath $defaultConfigPath -PathType Leaf) { $defaultConfigPath } else { '' }
$ConfigurationPath = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json' -ParameterName 'ConfigurationPath' -CurrentValue $ConfigurationPath -DefaultValue $suggestedConfig

if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
    throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
}

# Historische Direktaufrufe behalten die bestehende Vorprüfung. Der Assessment-Vertrag liest und validiert Konfiguration,
# Member-Metadaten und Auswahl einmalig innerhalb seines Batch-Helpers.
$targetMembers = if ($AssessmentContract) {
    @($GovernedTenantFqdn | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
}
else {
    @(Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn)
}
$prefetchedRelationshipWasSupplied = $PSBoundParameters.ContainsKey('PrefetchedRelationship')
$prefetchedMemberWasSupplied = $PSBoundParameters.ContainsKey('PrefetchedMember')

$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Templates mit Beziehungen vergleichen'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    AccessCapability            = 'ComparisonRead'
    Operation                   = {
        param($masterSession)

        $comparisonParameters = @{
            MasterSession       = $masterSession
            GoverningTenantFqdn = $GoverningTenantFqdn
            ConfigurationPath   = $ConfigurationPath
            GovernedTenantFqdn  = $targetMembers
            SkipMemberLimit     = $true
            AssessmentContract  = [bool] $AssessmentContract
        }

        if ($prefetchedRelationshipWasSupplied) {
            $comparisonParameters.PrefetchedRelationship = $PrefetchedRelationship
            $comparisonParameters.RelationshipInventoryComplete = [bool] $RelationshipInventoryComplete
            $comparisonParameters.RelationshipInventoryIssue = [string] $RelationshipInventoryIssue
        }

        if ($prefetchedMemberWasSupplied) {
            $comparisonParameters.PrefetchedMember = $PrefetchedMember
        }

        @(Invoke-GovernanceRelationshipComparison @comparisonParameters)
    }
}

$comparisonResults = @(Invoke-MasterGovernanceOperation @operationParameters)

# Im interaktiven Toolkit fasst der Launcher mehrere Member zusammen; Direktaufrufe erhalten dieselbe Übersicht hier.
if ($null -eq (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn)) {
    if ($AssessmentContract) {
        Write-GovernanceMaintenanceAssessmentSummary -Result $comparisonResults
    }
    else {
        Write-GovernanceComparisonSummary -Result $comparisonResults
    }
}

$comparisonResults
