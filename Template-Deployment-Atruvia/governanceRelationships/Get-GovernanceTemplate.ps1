#Requires -Version 7.6

<#
.SYNOPSIS
    Liest rein lesend die verwalteten Governance Policy Templates aus Master001 über Microsoft Graph v1.0.

.DESCRIPTION
    Dieses Discovery-Skript (Menüpunkt [2] im Governance Relationship Toolkit) initialisiert die AzureApiEngine,
    authentifiziert automatisch an Master001, stellt die erforderliche Verzeichnisrolle bereit und ruft ausschließlich
    lesend (GET /v1.0/directory/tenantGovernance/governancePolicyTemplates) die verwalteten Policy Templates ab. Es
    kann entweder auf ein Gruppenpräfix (-Prefix Bnk, Atr oder Rss), auf die Tenant-Gruppe eines bestimmten Members
    (-GovernedTenantFqdn zusammen mit -ConfigurationPath) oder ohne Filter auf alle verwalteten Gruppen angewendet
    werden. Es verändert niemals Daten in Master001 oder in einem Member-Tenant.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants. Fehlt der Wert im interaktiven Aufruf, fragt
    das Skript ihn gezielt ab.

.PARAMETER Prefix
    Optionaler Filter auf genau ein Gruppenpräfix: Bnk, Atr oder Rss.

.PARAMETER GovernedTenantFqdn
    Optionaler Member-FQDN, dessen Gruppenpräfix anhand von -ConfigurationPath bestimmt wird.

.PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json (erforderlich, wenn -GovernedTenantFqdn angegeben ist).

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Optionale PIM-Aktivierungsdauer (1 bis 1440 Minuten); ohne Angabe legt Master001 die Dauer fest.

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
    PSCustomObject je verwaltetem Template mit Zusammenfassungsfeldern sowie den vollständigen Rollen- und
    Anwendungszuweisungen aus den Graph-Sammlungen delegatedAdministrationRoleAssignments und
    multiTenantApplicationsToProvision.

.NOTES
    Rein lesende Discovery-Operation gegen Master001 ohne Member-Anmeldung.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [ValidateSet('', 'Bnk', 'Atr', 'Rss')]
    [string] $Prefix = '',

    [Parameter()]
    [string] $GovernedTenantFqdn = '',

    [Parameter()]
    [string] $ConfigurationPath = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Governance-Toolkit: Templates lesen',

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
# Parameterprüfung und rein lesende Master001-Abfrage
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

# Fehlenden Master-FQDN nur dann interaktiv erfragen, wenn er nicht über die Kommandozeile übergeben wurde.
$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn

if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
    }

    $null = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
}

$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Governance-Templates lesen'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    Operation                   = {
        $templateQueryParameters = @{
            Prefix              = $Prefix
            GovernedTenantFqdn  = $GovernedTenantFqdn
            ConfigurationPath   = $ConfigurationPath
            GoverningTenantFqdn = $GoverningTenantFqdn
        }
        $templates = @(Get-MasterGovernanceTemplate @templateQueryParameters)
        # Detaildarstellung und Automationsergebnis bewusst trennen: Die Konsole erhält die aufbereiteten Details,
        # während direkte Skriptaufrufe dieselben vollständigen, verschachtelten Template-Objekte zurückbekommen.
        Write-GovernanceTemplateList -GoverningTenantFqdn $GoverningTenantFqdn -Template $templates
        $templates
    }
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

@(Invoke-MasterGovernanceOperation @operationParameters)
