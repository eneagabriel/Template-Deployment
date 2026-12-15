#Requires -Version 7.6

<#
.SYNOPSIS
    Liest rein lesend gefilterte Governance-Beziehungen aus Master001 für Inventar- und Kompatibilitätsaufrufe.

.DESCRIPTION
    Dieses Discovery-Skript (sichtbarer Menüpunkt [3] sowie historische direkte Aktionen [3] und [4]) initialisiert die
    AzureApiEngine, authentifiziert automatisch an Master001, stellt die erforderliche Verzeichnisrolle bereit und liest
    über Microsoft Graph v1.0 (GET /directory/tenantGovernance/governanceRelationships) die vollständige, paginierte
    Beziehungsliste genau einmal sowie die Policy Templates genau einmal. Die Konfiguration (governanceRelationships.json)
    ist der Verwaltungsumfang und kein Sichtbarkeitsfilter: Sie klassifiziert Tenants als konfiguriert, nicht konfiguriert
    oder mehrdeutig, entfernt aber niemals eine Beziehung. Der Beziehungsumfang wählt nur die Anzeige: AllInMaster
    (Standard) zeigt alle Beziehungen des Masters, ConfiguredMembers nur die der konfigurierten Member, OneMember die eines
    einzelnen Members. Ein nicht auflösbarer konfigurierter FQDN bricht nichts ab und erscheint als Diagnose. Die
    Statusauswahl erfolgt danach lokal, weil für diesen Endpunkt kein verlässlich unterstützter Status-OData-Filter belegt
    ist. Standard ist Active, damit historische beendete Beziehungen die skalierbare Operatoransicht nicht überfluten.
    Historische Direktaufrufe behalten die bisherige rohe Gesamtsicht. Der sichtbare Menühandler aktiviert
    -InventoryContract, um ein stabiles, mit OriginalObject kompatibles Inventarobjekt mit Konfigurations-, Template- und
    Systemzustand zurückzugeben. Das Skript arbeitet ausschließlich lesend und verändert keinen Tenant-Zustand.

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
    Kompatibilitätsschalter für den bisherigen konfigurierten Member-Umfang. Er entspricht -RelationshipScope
    ConfiguredMembers. Ohne Angabe eines Umfangs bleibt das Inventar standardmäßig vollständig.

.PARAMETER RelationshipScope
    Fachlicher Beziehungsumfang: AllInMaster (Standard), ConfiguredMembers oder OneMember. AllInMaster zeigt alle
    Beziehungen des Masters einschließlich nicht konfigurierter Tenants; ConfiguredMembers zeigt nur die Beziehungen
    konfigurierter Member; OneMember zeigt die Beziehungen des mit -GovernedTenantFqdn gewählten Members.

.PARAMETER InventoryContract
    Aktiviert für sichtbare Menüausgabe ein stabiles normiertes Ergebnis mit OriginalObject. Ohne Schalter bleibt die
    bisherige direkte Ausgabe unveränderter Graph-Objekte bestehen.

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
    Ohne -InventoryContract unveränderte Graph-Beziehungsobjekte. Mit -InventoryContract stabile Inventarobjekte mit
    Member-, Template-, Snapshot- und OriginalObject-Feldern sowie MemberConfigurationState, GovernedTenantName,
    TemplateManagementState, TemplateExists und IsSystemRelationship.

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
    [ValidateSet('', 'AllInMaster', 'ConfiguredMembers', 'OneMember')]
    [string] $RelationshipScope = '',

    [Parameter()]
    [switch] $InventoryContract,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(120, 120)]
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

if ($ConfiguredMembersOnly -and [string]::IsNullOrWhiteSpace($RelationshipScope)) {
    $RelationshipScope = 'ConfiguredMembers'
}

if ([string]::IsNullOrWhiteSpace($RelationshipScope)) {
    $RelationshipScope = 'AllInMaster'
}

if ($RelationshipScope -eq 'ConfiguredMembers' -and [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    throw '-ConfigurationPath ist für den Umfang konfigurierter Member erforderlich.'
}

if ($ConfiguredMembersOnly -and -not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
    throw '-ConfiguredMembersOnly und -GovernedTenantFqdn können nicht gemeinsam angegeben werden.'
}

if ($RelationshipScope -eq 'OneMember') {
    if ([string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
        throw '-GovernedTenantFqdn ist für den Umfang eines einzelnen Members erforderlich.'
    }
}
elseif ($RelationshipScope -eq 'ConfiguredMembers' -and -not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
    throw '-GovernedTenantFqdn und der Umfang konfigurierter Member können nicht gemeinsam angegeben werden.'
}
elseif ($RelationshipScope -eq 'AllInMaster' -and -not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
    $RelationshipScope = 'OneMember'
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

        # Ein gemeinsames Live-Inventar für alle Beziehungsumfänge. Die Konfiguration klassifiziert nur und entfernt
        # keine Beziehung; nicht auflösbare konfigurierte Member bleiben als Diagnose sichtbar.
        $selectedFqdn = [string] $GovernedTenantFqdn
        $masterInventoryParameters = @{
            MasterSession       = $masterSession
            ConfigurationPath   = $ConfigurationPath
            GoverningTenantFqdn = $GoverningTenantFqdn
        }

        # Beim Einzel-Member wird nur dessen fehlende Tenant-ID aufgelöst; alle übrigen Member bleiben unberührt.
        if ($RelationshipScope -eq 'OneMember') {
            $masterInventoryParameters.ResolveOnlyFqdn = @($selectedFqdn)
        }

        $masterInventory = New-GovernanceMasterInventory @masterInventoryParameters
        $unresolvedMembers = @($masterInventory.UnresolvedMembers)
        $ambiguousMembers = @($masterInventory.AmbiguousConfigurations)
        $displayMembers = @($masterInventory.ConfiguredMembers)
        $selectedMember = $null
        $memberId = ''

        if ($RelationshipScope -eq 'OneMember') {
            if ($masterInventory.ConfiguredMemberByFqdn.ContainsKey($selectedFqdn)) {
                $configuredSelection = $masterInventory.ConfiguredMemberByFqdn[$selectedFqdn]
                $selectedMember = $configuredSelection
                $memberId = [string] $configuredSelection.TenantId
            }
            elseif ($selectedFqdn -match $script:GuidPattern -and $masterInventory.ConfiguredMemberByTenantId.ContainsKey($selectedFqdn)) {
                $selectedMember = $masterInventory.ConfiguredMemberByTenantId[$selectedFqdn]
                $memberId = [string] $selectedMember.TenantId
            }
            else {
                # Nicht konfigurierter Tenant (nur im Direktaufruf möglich): Tenant-ID über den Sitzungs-Cache auflösen.
                $memberId = [string] (Resolve-GovernanceTenantId -Tenant $selectedFqdn)

                if ([string]::IsNullOrWhiteSpace($memberId)) {
                    $unresolvedMembers += [pscustomobject]@{
                        MemberName       = $selectedFqdn
                        MemberTenantFqdn = $selectedFqdn
                        TenantId         = ''
                        Reason           = "Die Tenant-ID von '$selectedFqdn' konnte nicht aufgelöst werden."
                    }
                }
            }

            $selectedHeader = if ($null -ne $selectedMember) {
                $selectedMember
            }
            else {
                [pscustomobject]@{
                    Order               = 1
                    MemberName          = $selectedFqdn
                    MemberTenantFqdn    = $selectedFqdn
                    TenantPrimaryDomain = $selectedFqdn
                    TenantId            = $memberId
                }
            }
            $displayMembers = @($selectedHeader)
            $ambiguousMembers = @(
                $ambiguousMembers | Where-Object {
                    $null -ne $selectedMember -and
                    [string]::Equals([string] $_.MemberTenantFqdn, [string] $selectedMember.MemberTenantFqdn, [System.StringComparison]::OrdinalIgnoreCase)
                }
            )

            if (-not [string]::IsNullOrWhiteSpace($memberId)) {
                $preflightError = Get-MemberPreflightError -MemberFqdn $selectedFqdn -MemberTenantId $memberId -MasterTenantId $masterSession.TenantId

                if ($preflightError) {
                    throw $preflightError
                }
            }
        }

        # Beziehungen ausschließlich nach fachlichem Umfang auswählen; die Konfiguration entfernt keine Objekte.
        $relationships = @($masterInventory.Relationships)

        if ($RelationshipScope -eq 'OneMember') {
            $memberRelationships = $null

            $relationships = if (
                -not [string]::IsNullOrWhiteSpace($memberId) -and
                $masterInventory.RelationshipsByGovernedTenantId.TryGetValue($memberId, [ref] $memberRelationships)
            ) {
                @($memberRelationships)
            }
            else {
                @()
            }
        }
        elseif ($RelationshipScope -eq 'ConfiguredMembers') {
            $relationships = @(
                $relationships | Where-Object {
                    $relationshipTenantId = [string] (Get-SafeProperty -InputObject $_ -Name 'governedTenantId')

                    $masterInventory.ConfiguredMemberByTenantId.ContainsKey($relationshipTenantId) -or
                    $masterInventory.AmbiguousMemberByTenantId.ContainsKey($relationshipTenantId)
                }
            )
        }

        $filteredRelationships = @(
            Select-GovernanceRelationshipByStatus -Relationship $relationships -RelationshipStatus $RelationshipStatus
        )
        $templateDisplayNames = [System.Collections.Generic.Dictionary[string, string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )
        $templateDisplayNameTable = @{}

        foreach ($templateEntry in @($masterInventory.Templates)) {
            $templateId = [string] $templateEntry.Id
            $templateName = [string] $templateEntry.DisplayName

            if (-not [string]::IsNullOrWhiteSpace($templateId) -and -not [string]::IsNullOrWhiteSpace($templateName)) {
                $templateDisplayNames[$templateId] = $templateName
                $templateDisplayNameTable[$templateId] = $templateName
            }
        }

        if ($InventoryContract) {
            $inventory = @(
                foreach ($relationship in $filteredRelationships) {
                    $relationshipTenantId = [string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')
                    $relationshipMember = if ($masterInventory.ConfiguredMemberByTenantId.ContainsKey($relationshipTenantId)) {
                        $masterInventory.ConfiguredMemberByTenantId[$relationshipTenantId]
                    }
                    elseif ($masterInventory.AmbiguousMemberByTenantId.ContainsKey($relationshipTenantId)) {
                        # Eine mehrdeutige Konfiguration wird berichtet, aber nie als eindeutige Zuordnung verwendet.
                        $masterInventory.AmbiguousMemberByTenantId[$relationshipTenantId]
                    }
                    else {
                        $null
                    }
                    $policyId = [string] (
                        Get-SafeProperty -InputObject (Get-SafeProperty -InputObject $relationship -Name 'policySnapshot') -Name 'policyId'
                    )
                    $templateEntry = if (-not [string]::IsNullOrWhiteSpace($policyId) -and $masterInventory.TemplateById.ContainsKey($policyId)) {
                        $masterInventory.TemplateById[$policyId]
                    }
                    else {
                        $null
                    }
                    $convertParameters = @{
                        Relationship        = $relationship
                        Member              = $relationshipMember
                        TemplateDisplayName = $templateDisplayNameTable
                        TemplateEntry       = $templateEntry
                    }
                    ConvertTo-GovernanceRelationshipInventoryObject @convertParameters
                }
            )

            # Konfigurierte Member zuerst in Konfigurationsreihenfolge, danach mehrdeutige und nicht konfigurierte Tenants.
            $stateRank = { switch ([string] $_.MemberConfigurationState) { 'Konfiguriert' { 0 } 'Mehrdeutig' { 1 } default { 2 } } }
            $unconfiguredName = { if ([string] $_.MemberConfigurationState -eq 'Konfiguriert') { '' } else { [string] $_.GovernedTenantName } }
            $unconfiguredId = { if ([string] $_.MemberConfigurationState -eq 'Konfiguriert') { '' } else { [string] $_.GovernedTenantId } }
            $inventory = @(
                $inventory | Sort-Object -Property @(
                    @{ Expression = $stateRank }
                    @{ Expression = { $_.MemberOrder } }
                    @{ Expression = $unconfiguredName }
                    @{ Expression = $unconfiguredId }
                    @{ Expression = { $_.PolicyTemplateDisplayName } }
                    @{ Expression = { $_.PolicyTemplateVersion } }
                    @{ Expression = { $_.RelationshipId } }
                )
            )
            $writeParameters = @{
                Member             = $displayMembers
                SelectedMember     = if ($RelationshipScope -eq 'OneMember') { $selectedHeader } else { $null }
                RelationshipStatus = $RelationshipStatus
                Relationship       = $inventory
                Inventory          = $masterInventory
                Scope              = $RelationshipScope
                UnresolvedMembers  = $unresolvedMembers
                AmbiguousMembers   = $ambiguousMembers
            }
            Write-GovernanceRelationshipInventory @writeParameters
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

@(Invoke-MasterGovernanceOperation @operationParameters)
