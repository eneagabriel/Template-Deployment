#Requires -Version 7.6

<#
.SYNOPSIS
    Liest rein lesend gefilterte Governance-Beziehungen aller Member oder eines bestimmten Member-FQDNs aus Master001.

.DESCRIPTION
    Dieses Discovery-Skript (Menüpunkte [3] und [4] im Governance Relationship Toolkit) initialisiert die
    AzureApiEngine, authentifiziert automatisch an Master001, stellt die erforderliche Verzeichnisrolle bereit und liest
    über Microsoft Graph v1.0 (GET /directory/tenantGovernance/governanceRelationships) entweder sämtliche ausgehenden
    Governance-Beziehungen (ohne -GovernedTenantFqdn) oder gezielt die Beziehungen eines angegebenen Member-Tenants
    (mit -GovernedTenantFqdn). Die bestehende Pagination wird vollständig verarbeitet; die Statusauswahl erfolgt danach
    lokal, weil für diesen Endpunkt kein verlässlich unterstützter Status-OData-Filter belegt ist. Standard ist Active,
    damit historische beendete Beziehungen die skalierbare Operatoransicht nicht überfluten. Das Skript arbeitet
    ausschließlich lesend und verändert keinen Tenant-Zustand.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Optionaler FQDN oder Tenant-GUID eines einzelnen Member-Tenants zur gezielten Filterung (Menüpunkt [4]).

.PARAMETER PromptForMember
    Fordert im interaktiven Betrieb die Eingabe von -GovernedTenantFqdn an, falls der Wert leer übergeben wurde.

.PARAMETER RelationshipStatus
    Statusfilter Active (Standard), Terminated oder All. Pending-Governance-Requests gehören nicht zu diesem
    Beziehungsstatusfilter.

.PARAMETER ConfigurationPath
    Optionaler Pfad zur governanceRelationships.json. Bei gesetztem Member-Filter wird der FQDN gegen die konfigurierte
    Member-Liste geprüft, bevor seine governedTenantId verwendet wird.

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
    PSCustomObject-Elemente der gefilterten Governance-Beziehungen im unveränderten Graph-Schema.

.NOTES
    Rein lesende Discovery-Operation gegen Master001 ohne Member-Anmeldung.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [string] $GovernedTenantFqdn = '',

    [Parameter()]
    [switch] $PromptForMember,

    [Parameter()]
    [ValidateSet('Active', 'Terminated', 'All')]
    [string] $RelationshipStatus = 'Active',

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
    [string] $RoleActivationJustification = 'Governance-Toolkit: Beziehungen lesen',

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
# Parameterprüfung und rein lesende Beziehungsabfrage in Master001
# ---------------------------------------------------------------------------

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

# Fehlende Pflichtangaben bedarfsgesteuert abfragen.
$GoverningTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Master-Tenant FQDN (Master001)' -ParameterName 'GoverningTenantFqdn' -CurrentValue $GoverningTenantFqdn

if ($PromptForMember -and [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
    $GovernedTenantFqdn = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN' -ParameterName 'GovernedTenantFqdn' -CurrentValue $GovernedTenantFqdn
}

if (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn) -and -not (Test-TenantIdentifier -Value $GovernedTenantFqdn)) {
    throw "Ungültiger Tenant-Bezeichner '$GovernedTenantFqdn'; erwartet wird ein FQDN oder eine Tenant-GUID."
}

if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Die Konfigurationsdatei existiert nicht: $ConfigurationPath"
    }

    if (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
        $configuredMember = @(
            Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        )

        $GovernedTenantFqdn = if ($configuredMember.Count -eq 1) { [string] $configuredMember[0] } else { '' }
    }
}

$operationParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    EngineModulePath            = $EngineModulePath
    OperationTitle              = 'Governance-Beziehungen lesen'
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
    Operation                   = {
        param($masterSession)

        $memberId = ''

        if (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
            $memberId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)
            $preflightError = Get-MemberPreflightError -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberId -MasterTenantId $masterSession.TenantId

            if ($preflightError) {
                throw $preflightError
            }

            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterSession.TenantId)
        }
        else {
            $relationships = @(Get-AllGovernanceRelationship -GoverningTenantId $masterSession.TenantId)
        }

        # Status wird erst nach allen vorhandenen Seiten lokal ausgewertet; die Graph-Objekte bleiben unverändert.
        $filteredRelationships = @(
            Select-GovernanceRelationshipByStatus -Relationship $relationships -RelationshipStatus $RelationshipStatus
        )
        $templateDisplayNames = @{}

        # Namen einmal aus der bereits paginierten Template-Liste auflösen, niemals je Beziehung neu abfragen.
        if ($filteredRelationships.Count -gt 0) {
            foreach ($template in @(Get-GraphCollection -Uri $script:PolicyTemplatesEndpoint)) {
                $templateId = [string] (Get-SafeProperty -InputObject $template -Name 'id')
                $templateName = [string] (Get-SafeProperty -InputObject $template -Name 'displayName')

                if (-not [string]::IsNullOrWhiteSpace($templateId) -and -not [string]::IsNullOrWhiteSpace($templateName)) {
                    $templateDisplayNames[$templateId] = $templateName
                }
            }
        }

        $listParameters = @{
            GoverningTenantFqdn = $GoverningTenantFqdn
            GovernedTenantFqdn  = $GovernedTenantFqdn
            GovernedTenantId    = $memberId
            RelationshipStatus  = $RelationshipStatus
            TemplateDisplayName = $templateDisplayNames
            Relationship        = $filteredRelationships
        }
        Write-GovernanceRelationshipList @listParameters
        $filteredRelationships
    }
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

@(Invoke-MasterGovernanceOperation @operationParameters)
