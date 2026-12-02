#Requires -Version 7.6

<#
.SYNOPSIS
    Liest rein lesend gefilterte Governance-Beziehungen aus Master001 für Inventar- und Kompatibilitätsaufrufe.

.DESCRIPTION
    Dieses Discovery-Skript (sichtbarer Menüpunkt [3] sowie historische direkte Aktionen [3] und [4]) initialisiert die
    AzureApiEngine, authentifiziert automatisch an Master001, stellt die erforderliche Verzeichnisrolle bereit und liest
    über Microsoft Graph v1.0 (GET /directory/tenantGovernance/governanceRelationships) entweder sämtliche ausgehenden
    Governance-Beziehungen (ohne -GovernedTenantFqdn) oder gezielt die Beziehungen eines angegebenen Member-Tenants
    (mit -GovernedTenantFqdn). Die bestehende Pagination wird vollständig verarbeitet; die Statusauswahl erfolgt danach
    lokal, weil für diesen Endpunkt kein verlässlich unterstützter Status-OData-Filter belegt ist. Standard ist Active,
    damit historische beendete Beziehungen die skalierbare Operatoransicht nicht überfluten. Historische Direktaufrufe
    behalten die bisherige rohe Gesamtsicht. Der neue sichtbare Menühandler aktiviert -ConfiguredMembersOnly und
    -InventoryContract, um ausschließlich konfigurierte Member zu zeigen und zusätzlich ein stabiles, mit OriginalObject
    kompatibles Inventarobjekt zurückzugeben. Das Skript arbeitet ausschließlich lesend und verändert keinen Tenant-Zustand.

.PARAMETER GoverningTenantFqdn
    Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Optionaler FQDN oder Tenant-GUID eines einzelnen Member-Tenants zur gezielten Filterung (historischer direkter
    Action [4] oder finale sichtbare Einzel-Member-Auswahl [3]).

.PARAMETER PromptForMember
    Historischer Legacy-Hilfsmodus, der eine FQDN-Eingabe anfordert. Die sichtbare Menüoperation [3] liefert stattdessen
    eine bereits validierte skalare Auswahl und setzt diesen Schalter nicht.

.PARAMETER RelationshipStatus
    Statusfilter Active (Standard), Terminated oder All. Pending-Governance-Requests gehören nicht zu diesem
    Beziehungsstatusfilter.

.PARAMETER ConfigurationPath
    Optionaler Pfad zur governanceRelationships.json. Bei gesetztem Member-Filter wird der FQDN gegen die konfigurierte
    Member-Liste geprüft, bevor seine governedTenantId verwendet wird.

.PARAMETER ConfiguredMembersOnly
    Interner Sichtbarkeitsmodus des finalen sichtbaren Menüpunkts [3]. Ohne Member-Filter werden Beziehungen nur für
    konfigurierte Member zurückgegeben. Historische direkte Aufrufe lassen den Schalter aus und behalten die alte
    vollständige Master-Sicht.

.PARAMETER InventoryContract
    Aktiviert für sichtbare Menüausgabe ein stabiles normiertes Ergebnis mit OriginalObject. Ohne Schalter bleibt die
    bisherige direkte Ausgabe unveränderter Graph-Objekte bestehen.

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
    Ohne -InventoryContract unveränderte Graph-Beziehungsobjekte. Mit -InventoryContract stabile Inventarobjekte mit
    Member-, Template-, Snapshot- und OriginalObject-Feldern.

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
    [switch] $ConfiguredMembersOnly,

    [Parameter()]
    [switch] $InventoryContract,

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
    $ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath

    if (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
        $configuredMember = @(
            Get-GovernedTenantList -GovernedTenantFqdn $GovernedTenantFqdn -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        )

        $GovernedTenantFqdn = if ($configuredMember.Count -eq 1) { [string] $configuredMember[0] } else { '' }
    }
}

if ($ConfiguredMembersOnly -and [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    throw '-ConfigurationPath ist für -ConfiguredMembersOnly erforderlich.'
}

if ($ConfiguredMembersOnly -and -not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
    throw '-ConfiguredMembersOnly und -GovernedTenantFqdn können nicht gemeinsam angegeben werden.'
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
    AccessCapability            = 'RelationshipRead'
    Operation                   = {
        param($masterSession)

        $memberId = ''
        $memberMetadata = @()
        $sharedToolkitContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn
        $sharedMemberMetadata = @()

        if ($null -ne $sharedToolkitContext) {
            $sharedMemberMetadata = @(
                Get-SafeArray -InputObject $sharedToolkitContext -Name 'ConfiguredMemberMetadata' |
                    ForEach-Object { $_.PSObject.Copy() }
            )
        }

        if (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
            $memberId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)
            $preflightError = Get-MemberPreflightError -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberId -MasterTenantId $masterSession.TenantId

            if ($preflightError) {
                throw $preflightError
            }

            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterSession.TenantId)

            if ($InventoryContract) {
                if ($sharedMemberMetadata.Count -gt 0) {
                    $memberMetadata = @(
                        $sharedMemberMetadata |
                            Where-Object {
                                [string]::Equals(
                                    [string] $_.MemberTenantFqdn,
                                    $GovernedTenantFqdn,
                                    [System.StringComparison]::OrdinalIgnoreCase
                                )
                            }
                    )
                }
                elseif (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
                    $configuredMemberParameters = @{
                        ConfigurationPath   = $ConfigurationPath
                        GoverningTenantFqdn = $GoverningTenantFqdn
                    }
                    $memberMetadata = @(
                        Get-GovernanceConfiguredMemberMetadata @configuredMemberParameters |
                            Where-Object {
                                [string]::Equals(
                                    [string] $_.MemberTenantFqdn,
                                    $GovernedTenantFqdn,
                                    [System.StringComparison]::OrdinalIgnoreCase
                                )
                            }
                    )
                }

                if ($memberMetadata.Count -eq 0) {
                    $memberMetadata = @([pscustomobject]@{
                            Order            = 1
                            MemberName       = $GovernedTenantFqdn
                            MemberTenantFqdn = $GovernedTenantFqdn
                            TenantId         = $memberId
                        })
                }
                else {
                    $memberMetadata[0].TenantId = $memberId
                }
            }
        }
        else {
            if ($ConfiguredMembersOnly) {
                $memberMetadata = if ($sharedMemberMetadata.Count -gt 0) {
                    @($sharedMemberMetadata)
                }
                else {
                    $configuredMemberParameters = @{
                        ConfigurationPath   = $ConfigurationPath
                        GoverningTenantFqdn = $GoverningTenantFqdn
                    }
                    @(
                        Get-GovernanceConfiguredMemberMetadata @configuredMemberParameters
                    )
                }
                $configuredTenantIds = [System.Collections.Generic.HashSet[string]]::new(
                    [System.StringComparer]::OrdinalIgnoreCase
                )

                foreach ($configuredMember in $memberMetadata) {
                    $configuredTenantId = [string] $configuredMember.TenantId

                    if ($configuredTenantId -notmatch $script:GuidPattern) {
                        $configuredTenantId = [string] (
                            Resolve-GovernanceTenantId -Tenant $configuredMember.MemberTenantFqdn
                        )
                    }

                    $preflightParameters = @{
                        MemberFqdn     = $configuredMember.MemberTenantFqdn
                        MemberTenantId = $configuredTenantId
                        MasterTenantId = $masterSession.TenantId
                    }
                    $configuredPreflight = Get-MemberPreflightError @preflightParameters

                    if ($configuredPreflight) {
                        throw $configuredPreflight
                    }

                    $configuredMember.TenantId = $configuredTenantId
                    $null = $configuredTenantIds.Add($configuredTenantId)
                }
            }

            $relationships = @(Get-AllGovernanceRelationship -GoverningTenantId $masterSession.TenantId)

            if ($ConfiguredMembersOnly) {
                $relationships = @(
                    $relationships | Where-Object {
                        $configuredTenantIds.Contains(
                            [string] (Get-SafeProperty -InputObject $_ -Name 'governedTenantId')
                        )
                    }
                )
            }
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

        if ($InventoryContract) {
            $memberByTenantId = @{}

            foreach ($configuredMember in @($memberMetadata)) {
                $configuredTenantId = [string] $configuredMember.TenantId

                if (-not [string]::IsNullOrWhiteSpace($configuredTenantId)) {
                    $memberByTenantId[$configuredTenantId] = $configuredMember
                }
            }

            $inventory = @(
                foreach ($relationship in @($filteredRelationships)) {
                    $relationshipTenantId = [string] (
                        Get-SafeProperty -InputObject $relationship -Name 'governedTenantId'
                    )
                    $relationshipMember = if ($memberByTenantId.ContainsKey($relationshipTenantId)) {
                        $memberByTenantId[$relationshipTenantId]
                    }
                    elseif (@($memberMetadata).Count -eq 1) {
                        $memberMetadata[0]
                    }
                    else {
                        $null
                    }

                    $inventoryParameters = @{
                        Relationship       = $relationship
                        Member             = $relationshipMember
                        TemplateDisplayName = $templateDisplayNames
                    }
                    ConvertTo-GovernanceRelationshipInventoryObject @inventoryParameters
                }
            )
            $inventory = @(
                $inventory |
                    Sort-Object -Property MemberOrder, PolicyTemplateDisplayName, PolicyTemplateVersion, RelationshipId
            )
            $inventoryParameters = @{
                Member             = $memberMetadata
                SelectedMember     = if (@($memberMetadata).Count -eq 1 -and -not $ConfiguredMembersOnly) {
                    $memberMetadata[0]
                }
                else {
                    $null
                }
                RelationshipStatus = $RelationshipStatus
                Relationship       = $inventory
            }
            Write-GovernanceRelationshipInventory @inventoryParameters
            $inventory
        }
        else {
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
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $operationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

@(Invoke-MasterGovernanceOperation @operationParameters)
