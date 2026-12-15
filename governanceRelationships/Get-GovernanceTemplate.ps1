#Requires -Version 7.6

<#
.SYNOPSIS
    Liest die verwalteten Governance Policy Templates aus Master001 einmalig über Microsoft Graph v1.0.

.DESCRIPTION
    Dieses Discovery-Skript (Menüpunkt [2] im Governance Relationship Toolkit) initialisiert die AzureApiEngine,
    authentifiziert automatisch an Master001, stellt die erforderliche Verzeichnisrolle bereit und liest
    GET /v1.0/directory/tenantGovernance/governancePolicyTemplates mit vollständiger Pagination genau einmal. Alle
    gelesenen Templates werden lokal klassifiziert (verwaltet, nicht nachverfolgt, System, fehlerhafte Daten); die
    Konfiguration entfernt kein Template aus dem Inventar. Der Standardumfang Managed liefert wie bisher nur die
    verwalteten Templates der Präfixe Bnk, Atr und Rss; -TemplateScope All liefert das vollständige Inventar. Das Skript
    kann auf ein Gruppenpräfix (-Prefix Bnk, Atr oder Rss), auf die Tenant-Gruppe höchstens eines Members
    (-GovernedTenantFqdn zusammen mit -ConfigurationPath) oder ohne Filter auf alle verwalteten Gruppen angewendet werden;
    ausgelassene Templates werden mit Anzahl ausgewiesen. Direkte unpräfixierte Aufrufe benötigen keine Konfigurationsdatei.
    Es verändert niemals Governance Policy Templates, Einladungen, Requests oder Beziehungen und authentifiziert niemals
    einen Member-Tenant.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants. Fehlt der Wert im interaktiven Aufruf, fragt
    das Skript ihn gezielt ab.

.PARAMETER Prefix
    Optionaler Filter auf genau ein Gruppenpräfix: Bnk, Atr oder Rss.

.PARAMETER GovernedTenantFqdn
    Optional genau ein Member-FQDN, dessen Gruppenpräfix anhand von -ConfigurationPath bestimmt wird. Darf nicht
    gemeinsam mit -Prefix angegeben werden.

.PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json (erforderlich, wenn -GovernedTenantFqdn angegeben ist).

.PARAMETER TemplateScope
    Managed (Standard) liefert wie bisher nur die verwalteten Templates; All liefert das vollständige Inventar mit den
    Abschnitten Verwaltet, Nicht nachverfolgt, System (default) und Fehlerhafte Daten sowie Zählern je Zustand.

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
    PSCustomObject je angezeigtem Template mit stabilen bisherigen Feldern, Description, Verfügbarkeitszustand beider
    Zuweisungssammlungen, OriginalObject sowie den vollständigen Rollen- und Anwendungszuweisungen aus den Graph-
    Sammlungen delegatedAdministrationRoleAssignments und multiTenantApplicationsToProvision. Zusätzlich tragen die
    Objekte TemplateManagementState, ManagedPrefix und ManagedGroup.

.NOTES
    Rein lesende Governance-Discovery-Operation gegen Master001 ohne Member-Anmeldung. Eine gegebenenfalls erforderliche
    PIM-Selbstaktivierung gehört zur gemeinsamen Master-Rollenvorbereitung.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string] $GoverningTenantFqdn = '',

    [Parameter()]
    [ValidateSet('', 'Bnk', 'Atr', 'Rss')]
    [string] $Prefix = '',

    [Parameter()]
    [string[]] $GovernedTenantFqdn = @(),

    [Parameter()]
    [string] $ConfigurationPath = '',

    [Parameter()]
    [ValidateSet('Managed', 'All')]
    [string] $TemplateScope = 'Managed',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(120, 120)]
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
$requestedPrefix = $Prefix.Trim()
$providedMembers = @(
    $GovernedTenantFqdn |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim() }
)

if (-not [string]::IsNullOrWhiteSpace($requestedPrefix) -and $providedMembers.Count -gt 0) {
    throw '-Prefix und -GovernedTenantFqdn können nicht gemeinsam angegeben werden.'
}

if ($providedMembers.Count -gt 1) {
    throw 'Get-GovernanceTemplate unterstützt höchstens einen Member über -GovernedTenantFqdn.'
}

$requestedMembers = @($providedMembers | Select-Object -Unique)

if ($requestedMembers.Count -eq 1 -and [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    throw '-ConfigurationPath ist erforderlich, wenn -GovernedTenantFqdn angegeben wird.'
}

if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    $ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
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
    AccessCapability            = 'TemplateManagement'
    Operation                   = {
        # Genau ein vollständiger Graph-Abruf für alle Umfänge. Die Klassifikation entfernt nichts; der Umfang und die
        # Filter steuern ausschließlich, welche Templates angezeigt werden.
        $selectionParameters = @{
            Prefix              = $requestedPrefix
            GovernedTenantFqdn  = $requestedMembers
            ConfigurationPath   = $ConfigurationPath
            GoverningTenantFqdn = $GoverningTenantFqdn
        }
        $selection = Resolve-GovernanceTemplatePrefixSelection @selectionParameters
        $inventory = Get-GovernanceTemplateInventory
        $selectedPrefix = [System.Collections.Generic.HashSet[string]]::new(
            [string[]] $selection.Prefix,
            [System.StringComparer]::OrdinalIgnoreCase
        )

        if ($TemplateScope -eq 'All') {
            # Verwaltete Templates anderer Gruppen entfallen nur bei aktivem Präfix- oder Member-Filter.
            $templates = @(
                $inventory.Templates | Where-Object {
                    [string] $_.TemplateManagementState -ne 'ManagedTemplate' -or $selectedPrefix.Contains([string] $_.ManagedPrefix)
                }
            )
        }
        else {
            $managedParameters = @{
                Prefix              = $requestedPrefix
                GovernedTenantFqdn  = $requestedMembers
                ConfigurationPath   = $ConfigurationPath
                GoverningTenantFqdn = $GoverningTenantFqdn
                Template            = @($inventory.Templates | ForEach-Object { $_.OriginalObject })
            }
            $templates = @(Get-MasterGovernanceTemplate @managedParameters)
        }

        $shownIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($shownTemplate in $templates) {
            $null = $shownIds.Add([string] $shownTemplate.Id)
        }

        $omittedTemplates = @(
            $inventory.Templates | Where-Object {
                [string]::IsNullOrWhiteSpace([string] $_.Id) -or -not $shownIds.Contains([string] $_.Id)
            }
        )

        # Detaildarstellung und Automationsergebnis bewusst trennen: Die Konsole erhält die kompakte Inventarliste,
        # während direkte Skriptaufrufe dieselben vollständigen, verschachtelten Template-Objekte zurückbekommen.
        # -Diagnostic steuert ausschließlich die technische Ausführungsspur und erweitert keine Fachinventare.
        $templateListParameters = @{
            GoverningTenantFqdn = $GoverningTenantFqdn
            Template            = $templates
            Scope               = $TemplateScope
            OmittedTemplate     = $omittedTemplates
            FilterText          = [string] $selection.FilterText
        }
        Write-GovernanceTemplateList @templateListParameters

        if (-not [bool] $inventory.TemplateInventoryComplete) {
            Write-Log -Symbol Warning -Message "Template-Inventar: $([string] $inventory.TemplateInventoryIssue)"
        }

        $templates
    }
}

@(Invoke-MasterGovernanceOperation @operationParameters)
