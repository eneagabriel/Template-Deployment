#Requires -Version 7.6

<#
.SYNOPSIS
    Konfigurationsauswertung, Tenant-Gruppenzuordnung, Versionsvergleich und Abfrage verwalteter Policy Templates.

.DESCRIPTION
    Dieses Modul verwaltet das Einlesen der Konfigurationsdatei governanceRelationships.json, die eindeutige Zuordnung
    von Member-Tenants zu den Gruppenpräfixen Bnk, Atr und Rss, die numerische Versionsauswertung sowie das rein
    lesende Abrufen und Klassifizieren der Governance Policy Templates aus Master001 über Microsoft Graph v1.0.
    Lokale Template-Dateien im Ordner governanceTemplates werden dabei niemals gelesen; maßgeblich ist ausschließlich
    der Zustand in Microsoft Graph im Master001-Tenant.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Konfigurationsdatei, Tenant-Gruppen und Member-Listenbildung
# ---------------------------------------------------------------------------

function Resolve-ToolkitDefaultConfigurationPath {
    <#
    .SYNOPSIS
    Ermittelt den vorhandenen Standardpfad einer Konfigurationsdatei zum angegebenen Master001-FQDN oder leer.

    .DESCRIPTION
    Diese reine Hilfsfunktion prüft, ob unterhalb von governanceRelationships\<MasterFqdn>\governanceRelationships.json
    bereits eine Konfigurationsdatei liegt, um sie in interaktiven Eingabeaufforderungen als Vorschlagswert anzubieten.
    Sie ist im gemeinsam geladenen Templates-Modul verfügbar, damit interaktive fokussierte Skripte denselben Vorschlag
    wie Start-GovernanceToolkit.ps1 auch bei einem direkten Aufruf außerhalb des Launchers erhalten. Die Funktion arbeitet
    rein lokal ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER MasterFqdn
    Der primäre Domänenname des Master001-Tenants.

    .PARAMETER CurrentPath
    Bereits vom Aufrufer übergebener Pfad; hat stets Vorrang.

    .OUTPUTS
    System.String. Der übergebene Pfad, der gefundene Standardpfad oder eine leere Zeichenfolge.

    .NOTES
    Der Basisordner ist der übergeordnete Ordner von GovernanceToolkit, also der Ordner governanceRelationships.
    #>
    param(
        [AllowEmptyString()]
        [string] $MasterFqdn = '',

        [AllowEmptyString()]
        [string] $CurrentPath = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($CurrentPath)) {
        return $CurrentPath.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($MasterFqdn)) {
        return ''
    }

    $governanceRelationshipsRoot = Split-Path -Parent $PSScriptRoot
    $candidate = Join-Path -Path $governanceRelationshipsRoot -ChildPath (
        Join-Path -Path $MasterFqdn.Trim() -ChildPath 'governanceRelationships.json'
    )

    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return $candidate
    }

    return ''
}

function Resolve-GovernanceConfigurationFilePath {
    <#
    .SYNOPSIS
    Normalisiert den Konfigurationsparameter auf den eindeutigen Pfad der Datei governanceRelationships.json.

    .DESCRIPTION
    Diese lokale Vorprüfungsfunktion unterstützt den direkten Dateipfad wie bisher sowie einen Verzeichnispfad, wie
    ihn Start-GovernanceToolkit.ps1 beim Start erhält (beispielsweise
    governanceRelationships\6hys28.onmicrosoft.com). Bei einem Verzeichnis wird genau die Datei
    governanceRelationships.json in diesem Verzeichnis ausgewählt. Sie wird vor der Anmeldung an Master001 oder
    einem Member-Tenant aufgerufen, liest nur Dateisystem-Metadaten, verändert keinen Tenant-Zustand und ruft
    Microsoft Graph nicht auf. Fehlt das Ziel oder ist es weder Datei noch Verzeichnis, löst sie eine klare
    Ausnahme aus.

    .PARAMETER ConfigurationPath
    Dateipfad zu governanceRelationships.json oder Verzeichnispfad, in dem diese Datei liegt.

    .OUTPUTS
    System.String. Der aufgelöste absolute Dateipfad zu governanceRelationships.json.

    .NOTES
    Die Funktion legt keine Dateien oder Verzeichnisse an und greift nicht auf den Tenant zu.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ConfigurationPath
    )

    # Zuerst den vom Operator angegebenen Pfad auflösen und seine tatsächliche Form prüfen.
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigurationPath)

    if (Test-Path -LiteralPath $resolvedPath -PathType Container) {
        $resolvedPath = Join-Path -Path $resolvedPath -ChildPath 'governanceRelationships.json'
    }

    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
        throw "Die Konfigurationsdatei governanceRelationships.json wurde nicht gefunden: $resolvedPath"
    }

    return $resolvedPath
}

function Read-GovernanceConfiguration {
    <#
    .SYNOPSIS
    Liest die Datei governanceRelationships.json ein und prüft, dass sie zum angegebenen Master001-Tenant gehört.

    .DESCRIPTION
    Diese Konfigurationsfunktion wird vor jeder Tenant-Auflösung und Browser-Anmeldung in End-to-End-, Discovery- und
    Reconciliation-Skripten aufgerufen, sobald -ConfigurationPath angegeben ist. Sie liest die JSON-Datei ausschließlich
    lesend von der Festplatte, verändert weder Datei noch Tenant-Zustand und ruft Microsoft Graph nicht auf. Weicht
    governanceTenantPrimaryDomain vom erwarteten Master001-FQDN ab, bricht sie sofort mit einer klaren Ausnahme ab.

    .PARAMETER ConfigurationPath
    Der Pfad zur JSON-Konfigurationsdatei des Masters (governanceRelationships.json).

    .PARAMETER GoverningTenantFqdn
    Der primäre Domänenname (FQDN) des erwarteten Master001-Tenants.

    .OUTPUTS
    PSCustomObject. Das deserialisierte Konfigurationsobjekt.

    .NOTES
    Einzige Funktion des Toolkits, die Get-Content aufruft; es werden im Lauf niemals Zustandsdaten nach JSON zurückgeschrieben.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    # JSON-Inhalt einlesen und Master001-Domäne vor jeder Netzwerkanfrage gegen den Ziel-Master abgleichen.
    # Dateipfad oder übergebenes Tenant-Verzeichnis vor dem Lesen auf governanceRelationships.json normieren.
    $configurationFilePath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
    $configuration = Get-Content -LiteralPath $configurationFilePath -Raw | ConvertFrom-Json -ErrorAction Stop
    $configuredMaster = [string] (Get-SafeProperty -InputObject $configuration -Name 'governanceTenantPrimaryDomain')

    if ($configuredMaster -ne $GoverningTenantFqdn) {
        throw "Die Konfiguration gehört zum Master '$configuredMaster', nicht zu '$GoverningTenantFqdn': $configurationFilePath"
    }

    return $configuration
}

function Get-TenantGroupList {
    <#
    .SYNOPSIS
    Entnimmt die drei verwalteten Tenant-Gruppen samt ihrem Template-Präfix aus dem geladenen Konfigurationsobjekt.

    .DESCRIPTION
    Diese Aufbereitungsfunktion bildet aus dem Ergebnis von Read-GovernanceConfiguration für jede bekannte Gruppe
    (tenantGroupBank = Bnk, tenantGroupInhouse = Atr, tenantGroupResource = Rss) die normierten Member-Einträge mit
    TenantPrimaryDomain und TenantId. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert
    keinen Zustand. Fehlt eine Gruppe in der Datei, entsteht ein Eintrag mit leerer Liste.

    .PARAMETER Configuration
    Das geladene Konfigurationsobjekt aus Read-GovernanceConfiguration.

    .OUTPUTS
    PSCustomObject je Gruppe mit Name, Prefix und Entries; Aufruf immer mit @(...).

    .NOTES
    Unbekannte Eigenschaften außerhalb von $script:TenantGroupPrefixes werden für Präfixzuordnungen ignoriert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Configuration
    )

    # Definierte Gruppen in fester Reihenfolge durchlaufen und Domänen- sowie ID-Werte trimmen.
    foreach ($groupName in $script:TenantGroupPrefixes.Keys) {
        $entries = @(
            foreach ($entry in @(Get-SafeArray -InputObject $Configuration -Name $groupName)) {
                $memberName = ''

                foreach ($nameProperty in @(
                        'memberName', 'memberDisplayName', 'displayName', 'tenantDisplayName',
                        'tenantName', 'governedTenantName', 'name'
                    )) {
                    $candidateName = ([string] (Get-SafeProperty -InputObject $entry -Name $nameProperty)).Trim()

                    if (-not [string]::IsNullOrWhiteSpace($candidateName)) {
                        $memberName = $candidateName
                        break
                    }
                }

                [pscustomobject]@{
                    TenantPrimaryDomain = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantPrimaryDomain')).Trim()
                    TenantId            = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantId')).Trim()
                    MemberName          = $memberName
                }
            }
        )

        [pscustomobject]@{
            Name    = [string] $groupName
            Prefix  = [string] $script:TenantGroupPrefixes[$groupName]
            Entries = $entries
        }
    }
}

function Get-GovernanceConfiguredMemberMetadata {
    <#
    .SYNOPSIS
    Liefert die konfigurierten Member einmalig in stabiler Reihenfolge mit Anzeigename, FQDN, Tenant-ID, Gruppe und Präfix.

    .DESCRIPTION
    Diese lokale Konfigurationshilfsfunktion liest governanceRelationships.json über Read-GovernanceConfiguration und
    nutzt Get-TenantGroupList, sodass Interaktion, Validierung und Beziehungsinventar dieselbe Gruppen- und Präfixlogik
    verwenden. Doppelte FQDNs werden wie in Get-GovernedTenantList fallunabhängig nur einmal übernommen. Fehlt ein
    Anzeigename in der Konfiguration, wird der FQDN als stabiler, abwärtskompatibler Metadaten-Fallback verwendet. Der
    Assessment-Vertrag normalisiert diesen Fallback über New-GovernanceConfiguredMemberIdentityIndex zurück auf einen
    fehlenden MemberName, damit Anzeigename und FQDN nicht doppelt ausgegeben werden. Die Funktion ruft Microsoft Graph
    nicht auf, löst keine Tenant-ID auf und verändert keine Datei.

    .PARAMETER ConfigurationPath
    Pfad zur governanceRelationships.json oder zu deren Konfigurationsverzeichnis.

    .PARAMETER GoverningTenantFqdn
    Erwarteter Master001-FQDN zur Prüfung der Konfigurationszugehörigkeit.

    .OUTPUTS
    PSCustomObject je eindeutig konfiguriertem Member mit Order, MemberName, MemberTenantFqdn, TenantPrimaryDomain,
    TenantId, Group und Prefix.

    .NOTES
    Tenant-IDs können leer bleiben; die spätere Fachoperation löst solche Werte erst nach vollständiger Operatorauswahl auf.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn
    )

    $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
    $groups = @(Get-TenantGroupList -Configuration $configuration)
    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $members = [System.Collections.Generic.List[object]]::new()

    foreach ($group in $groups) {
        foreach ($entry in @($group.Entries)) {
            $fqdn = ([string] $entry.TenantPrimaryDomain).Trim()

            if ([string]::IsNullOrWhiteSpace($fqdn) -or -not $known.Add($fqdn)) {
                continue
            }

            $memberName = ([string] $entry.MemberName).Trim()

            if ([string]::IsNullOrWhiteSpace($memberName)) {
                $memberName = $fqdn
            }

            $members.Add([pscustomobject]@{
                    Order               = $members.Count + 1
                    MemberName          = $memberName
                    MemberTenantFqdn    = $fqdn
                    TenantPrimaryDomain = $fqdn
                    TenantId            = ([string] $entry.TenantId).Trim()
                    Group               = [string] $group.Name
                    Prefix              = [string] $group.Prefix
                })
        }
    }

    return $members.ToArray()
}

function Get-GovernanceMaintenanceMemberMetadata {
    <#
    .SYNOPSIS
    Lädt konfigurierte Member einmalig und kennzeichnet mehrdeutige Gruppen, Präfixe oder Tenant-IDs für Option [5].

    .DESCRIPTION
    Diese lokale Konfigurationsfunktion gehört ausschließlich zum schreibfähigen Wartungsablauf von sichtbarer Option
    [5]. Sie liest governanceRelationships.json genau einmal, gruppiert Einträge fallunabhängig nach FQDN und liefert
    friendly Name, FQDN, Tenant-ID, Gruppe und Präfix nur bei eindeutiger Zuordnung. Steht derselbe FQDN in mehreren
    Gruppen oder besitzt widersprüchliche Tenant-IDs, wird kein Präfix geraten: Das Ergebnis enthält ConfigurationError
    und beide Konfliktgruppen. Die Funktion ruft Microsoft Graph nicht auf und verändert keine Datei.

    .PARAMETER ConfigurationPath
    Pfad oder Verzeichnis der governanceRelationships.json.

    .PARAMETER GoverningTenantFqdn
    Erwarteter Master001-FQDN zur Konfigurationsprüfung.

    .OUTPUTS
    PSCustomObject je eindeutigem FQDN mit Order, MemberName, MemberTenantFqdn, TenantId, Group, Prefix,
    ConflictingGroups, ConfigurationError und ConfigurationResolved.

    .NOTES
    Bestehende Discovery- und Onboarding-Verträge bleiben unverändert; der engere Eindeutigkeitsvertrag wird nur von
    Update-GovernanceRelationship.ps1 (Option [5]) und Remove-GovernanceRelationshipCandidate.ps1 (Option [6])
    verwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn
    )

    $configurationParameters = @{
        ConfigurationPath   = $ConfigurationPath
        GoverningTenantFqdn = $GoverningTenantFqdn
    }
    $configuration = Read-GovernanceConfiguration @configurationParameters
    $groups = @(Get-TenantGroupList -Configuration $configuration)
    $byFqdn = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $orderedFqdns = [System.Collections.Generic.List[string]]::new()

    foreach ($group in $groups) {
        foreach ($entry in @(Get-SafeArray -InputObject $group -Name 'Entries')) {
            $fqdn = ([string] (Get-SafeProperty -InputObject $entry -Name 'TenantPrimaryDomain')).Trim()

            if ([string]::IsNullOrWhiteSpace($fqdn)) {
                continue
            }

            if (-not $byFqdn.ContainsKey($fqdn)) {
                $byFqdn[$fqdn] = [System.Collections.Generic.List[object]]::new()
                $orderedFqdns.Add($fqdn)
            }

            $byFqdn[$fqdn].Add([pscustomobject]@{
                    MemberName = [string] (Get-SafeProperty -InputObject $entry -Name 'MemberName')
                    TenantId   = [string] (Get-SafeProperty -InputObject $entry -Name 'TenantId')
                    Group      = [string] $group.Name
                    Prefix     = [string] $group.Prefix
                })
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($fqdn in $orderedFqdns) {
        $entries = @($byFqdn[$fqdn])
        $distinctGroups = @(
            $entries |
                Group-Object -Property Group |
                Sort-Object -Property Name
        )
        $distinctTenantIds = @(
            $entries |
                ForEach-Object { ([string] $_.TenantId).Trim() } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                Select-Object -Unique
        )
        $friendlyNames = @(
            $entries |
                ForEach-Object { ([string] $_.MemberName).Trim() } |
                Where-Object {
                    -not [string]::IsNullOrWhiteSpace($_) -and
                    -not [string]::Equals(
                        [string] $_,
                        $fqdn,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                } |
                Select-Object -Unique
        )
        $errors = [System.Collections.Generic.List[string]]::new()

        if ($distinctGroups.Count -gt 1) {
            $errors.Add(
                "Der Member '$fqdn' steht in mehreren Tenant-Gruppen: $(
                    (@($distinctGroups | ForEach-Object { [string] $_.Name }) -join ', ')
                )."
            )
        }

        if ($distinctTenantIds.Count -gt 1) {
            $errors.Add(
                "Der Member '$fqdn' besitzt widersprüchliche konfigurierte Tenant-IDs: $(
                    ($distinctTenantIds -join ', ')
                )."
            )
        }

        $resolved = $errors.Count -eq 0
        $singleEntry = if ($resolved -and $entries.Count -gt 0) {
            $entries[0]
        }
        else {
            $null
        }
        $memberName = if ($friendlyNames.Count -eq 1) {
            [string] $friendlyNames[0]
        }
        else {
            $null
        }
        $conflictingGroups = [string[]] @(
            $distinctGroups | ForEach-Object { [string] $_.Name }
        )
        $tenantId = if ($distinctTenantIds.Count -eq 1) {
            [string] $distinctTenantIds[0]
        }
        else {
            ''
        }

        $results.Add([pscustomobject]@{
                Order                = $results.Count + 1
                MemberName           = $memberName
                MemberTenantFqdn     = $fqdn
                TenantPrimaryDomain  = $fqdn
                MemberTenantId       = $tenantId
                TenantId             = $tenantId
                Group                = if ($resolved -and $null -ne $singleEntry) { [string] $singleEntry.Group } else { '' }
                Prefix               = if ($resolved -and $null -ne $singleEntry) { [string] $singleEntry.Prefix } else { '' }
                ConflictingGroups    = $conflictingGroups
                ConfigurationResolved = $resolved
                ConfigurationError   = if ($resolved) { '' } else { $errors.ToArray() -join ' ' }
            })
    }

    return $results.ToArray()
}

function New-GovernanceConfiguredMemberIdentityIndex {
    <#
    .SYNOPSIS
    Baut einmalige Tenant-ID- und FQDN-Indizes für konfigurierte Member-Identitäten auf.

    .DESCRIPTION
    Diese rein lokale Hilfsfunktion normalisiert bereits geladene, konfigurierte Member-Metadaten ohne erneutes Lesen der
    Konfigurationsdatei und ohne Microsoft-Graph-Aufruf. Anzeigename, primärer FQDN und kanonische Tenant-ID bleiben
    getrennte Felder. Ein Anzeige- oder FQDN-Fallback wird dabei nicht als freundlicher MemberName übernommen, sondern
    zu $null normalisiert. Die beiden fallunabhängigen Wörterbücher werden pro Vergleichslauf genau einmal aufgebaut;
    Resolve-GovernanceConfiguredMemberIdentity kann danach in konstanter Zeit nach Tenant-ID oder FQDN auflösen.

    .PARAMETER ConfiguredMember
    Bereits aus Get-GovernanceConfiguredMemberMetadata oder gleichwertiger Konfigurationsaufbereitung geladene Member.

    .OUTPUTS
    PSCustomObject mit MemberByTenantId, MemberByFqdn, AmbiguousTenantId, AmbiguousFqdn und Identity.

    .NOTES
    Doppelte freundliche Anzeigenamen beeinflussen die Identitätsauflösung nicht. Mehrdeutige Tenant-IDs oder FQDNs werden
    nicht stillschweigend auf den ersten Eintrag abgebildet.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @()
    )

    $readValue = {
        param(
            [AllowNull()]
            [object] $InputObject,

            [string[]] $PropertyName
        )

        if ($null -eq $InputObject) {
            return $null
        }

        if ($InputObject -is [System.Collections.IDictionary]) {
            foreach ($name in $PropertyName) {
                foreach ($key in @($InputObject.Keys)) {
                    if (
                        [string]::Equals(
                            [string] $key,
                            [string] $name,
                            [System.StringComparison]::OrdinalIgnoreCase
                        )
                    ) {
                        return $InputObject[$key]
                    }
                }
            }

            return $null
        }

        foreach ($name in $PropertyName) {
            $value = Get-SafeProperty -InputObject $InputObject -Name $name

            if ($null -ne $value) {
                return $value
            }
        }

        return $null
    }
    $memberByTenantId = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $memberByFqdn = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $ambiguousTenantIds = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $ambiguousFqdns = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $identities = [System.Collections.Generic.List[object]]::new()

    foreach ($configuredEntry in @($ConfiguredMember | Where-Object { $null -ne $_ })) {
        $memberFqdn = ([string] (& $readValue $configuredEntry @(
                    'MemberTenantFqdn', 'TenantPrimaryDomain', 'MemberFqdn'
                ))).Trim()
        $memberTenantId = ([string] (& $readValue $configuredEntry @(
                    'MemberTenantId', 'TenantId'
                ))).Trim()
        $friendlyName = ([string] (& $readValue $configuredEntry @(
                    'MemberName', 'MemberDisplayName', 'displayName', 'tenantDisplayName',
                    'tenantName', 'governedTenantName', 'name'
                ))).Trim()
        $memberName = if (
            [string]::IsNullOrWhiteSpace($friendlyName) -or
            (
                -not [string]::IsNullOrWhiteSpace($memberFqdn) -and
                [string]::Equals(
                    $friendlyName,
                    $memberFqdn,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            )
        ) {
            $null
        }
        else {
            $friendlyName
        }
        $identity = [pscustomobject]@{
            MemberName       = $memberName
            MemberTenantFqdn = $memberFqdn
            MemberTenantId   = $memberTenantId
            Order            = [int] (& $readValue $configuredEntry @('Order', 'MemberOrder'))
            Group            = [string] (& $readValue $configuredEntry @('Group', 'TenantGroup'))
            Prefix           = [string] (& $readValue $configuredEntry @('Prefix', 'TemplatePrefix'))
        }
        $identities.Add($identity)

        if (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
            if (
                -not $ambiguousFqdns.Contains($memberFqdn) -and
                $memberByFqdn.ContainsKey($memberFqdn)
            ) {
                $existing = $memberByFqdn[$memberFqdn]

                if (
                    -not [string]::Equals(
                        [string] $existing.MemberTenantId,
                        $memberTenantId,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                ) {
                    $null = $memberByFqdn.Remove($memberFqdn)
                    $null = $ambiguousFqdns.Add($memberFqdn)
                }
            }
            elseif (-not $ambiguousFqdns.Contains($memberFqdn)) {
                $memberByFqdn.Add($memberFqdn, $identity)
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($memberTenantId)) {
            if (
                -not $ambiguousTenantIds.Contains($memberTenantId) -and
                $memberByTenantId.ContainsKey($memberTenantId)
            ) {
                $existing = $memberByTenantId[$memberTenantId]

                if (
                    -not [string]::Equals(
                        [string] $existing.MemberTenantFqdn,
                        $memberFqdn,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )
                ) {
                    $null = $memberByTenantId.Remove($memberTenantId)
                    $null = $ambiguousTenantIds.Add($memberTenantId)
                }
            }
            elseif (-not $ambiguousTenantIds.Contains($memberTenantId)) {
                $memberByTenantId.Add($memberTenantId, $identity)
            }
        }
    }

    return [pscustomobject]@{
        MemberByTenantId = $memberByTenantId
        MemberByFqdn     = $memberByFqdn
        AmbiguousTenantId = $ambiguousTenantIds
        AmbiguousFqdn    = $ambiguousFqdns
        Identity         = $identities.ToArray()
    }
}

function Resolve-GovernanceConfiguredMemberIdentity {
    <#
    .SYNOPSIS
    Löst Anzeigename, FQDN und Tenant-ID eines konfigurierten Members aus einem vorab aufgebauten Identitätsindex auf.

    .DESCRIPTION
    Diese rein lokale Resolver-Funktion priorisiert eine vorhandene kanonische Tenant-ID und verwendet den normalisierten
    FQDN nur als Fallback. Sie liest keine Konfiguration erneut, fragt kein Verzeichnis ab und verwendet niemals den
    Anzeigenamen als Suchschlüssel. Ein nicht vorhandener oder FQDN-gleicher Anzeigename bleibt $null, damit die
    Darstellung den FQDN genau einmal ausgibt. Bei einer nicht auflösbaren Identität werden ausschließlich sichere
    Felder mit den Markern MemberIdentityUnresolved, MemberTenantFqdn und MemberTenantId diagnostiziert.

    .PARAMETER IdentityIndex
    Einmalig durch New-GovernanceConfiguredMemberIdentityIndex aufgebauter Index.

    .PARAMETER MemberTenantId
    Optionale kanonische Tenant-ID des gesuchten Members; wird vor dem FQDN ausgewertet.

    .PARAMETER MemberTenantFqdn
    Optionaler normalisierter FQDN als Fallback-Suchschlüssel.

    .OUTPUTS
    PSCustomObject mit MemberName, MemberTenantFqdn, MemberTenantId, Order, Group, Prefix, IdentityResolved und Diagnostics.

    .NOTES
    Die Funktion verändert den Index nicht. Der Aufrufer darf eine neu aufgelöste kanonische Tenant-ID einmalig ergänzen,
    ohne Konfiguration oder Microsoft Graph erneut zu lesen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $IdentityIndex,

        [AllowEmptyString()]
        [string] $MemberTenantId = '',

        [AllowEmptyString()]
        [string] $MemberTenantFqdn = ''
    )

    $normalizedTenantId = ([string] $MemberTenantId).Trim()
    $normalizedFqdn = ([string] $MemberTenantFqdn).Trim()
    $matched = $null

    if (
        -not [string]::IsNullOrWhiteSpace($normalizedTenantId) -and
        -not $IdentityIndex.AmbiguousTenantId.Contains($normalizedTenantId) -and
        $IdentityIndex.MemberByTenantId.ContainsKey($normalizedTenantId)
    ) {
        $matched = $IdentityIndex.MemberByTenantId[$normalizedTenantId]
    }
    elseif (
        -not [string]::IsNullOrWhiteSpace($normalizedFqdn) -and
        -not $IdentityIndex.AmbiguousFqdn.Contains($normalizedFqdn) -and
        $IdentityIndex.MemberByFqdn.ContainsKey($normalizedFqdn)
    ) {
        $matched = $IdentityIndex.MemberByFqdn[$normalizedFqdn]
    }

    $resolved = $null -ne $matched
    $diagnostics = [System.Collections.Generic.List[string]]::new()

    if (-not $resolved) {
        $diagnostics.Add('MemberIdentityUnresolved')
        $diagnostics.Add("MemberTenantFqdn=$normalizedFqdn")
        $diagnostics.Add("MemberTenantId=$normalizedTenantId")
    }

    $canonicalFqdn = if ($resolved -and -not [string]::IsNullOrWhiteSpace([string] $matched.MemberTenantFqdn)) {
        [string] $matched.MemberTenantFqdn
    }
    else {
        $normalizedFqdn
    }
    $canonicalTenantId = if (-not [string]::IsNullOrWhiteSpace($normalizedTenantId)) {
        $normalizedTenantId
    }
    elseif ($resolved) {
        [string] $matched.MemberTenantId
    }
    else {
        ''
    }

    return [pscustomobject]@{
        MemberName       = if ($resolved) { $matched.MemberName } else { $null }
        MemberTenantFqdn = $canonicalFqdn
        MemberTenantId   = $canonicalTenantId
        Order            = if ($resolved) { [int] $matched.Order } else { 0 }
        Group            = if ($resolved) { [string] $matched.Group } else { '' }
        Prefix           = if ($resolved) { [string] $matched.Prefix } else { '' }
        IdentityResolved = $resolved
        Diagnostics      = [string[]] $diagnostics.ToArray()
    }
}

function Resolve-MemberTenantGroup {
    <#
    .SYNOPSIS
    Ordnet einen Member-Tenant anhand der Konfiguration eindeutig genau einer Tenant-Gruppe und ihrem Präfix zu.

    .DESCRIPTION
    Diese Zuordnungsfunktion bestimmt in allen Template-, Vergleichs-, Request- und Beendigungsabläufen ohne
    Microsoft-Graph-Aufruf, welches Template-Präfix (Bnk, Atr oder Rss) in Master001 für einen Member-Tenant gilt. Sie
    vergleicht sowohl tenantPrimaryDomain als auch optional hinterlegte tenantId-GUIDs. Steht der Member in keiner oder
    in mehreren Gruppen gleichzeitig, liefert sie niemals einen Schätzwert, sondern gibt eine präzise Fehlermeldung im
    Feld Error zurück.

    .PARAMETER MemberFqdn
    Der primäre Domänenname (FQDN) des zuzuordnenden Member-Tenants.

    .PARAMETER MemberTenantId
    Optional bereits aufgelöste Tenant-GUID des Members zur zusätzlichen Zuordnung über tenantId.

    .PARAMETER TenantGroup
    Die aufbereiteten Gruppenobjekte aus Get-TenantGroupList.

    .PARAMETER ConfigurationPath
    Optionaler Dateipfad der Konfiguration für aussagekräftige Fehlermeldungen.

    .OUTPUTS
    PSCustomObject mit Group, Prefix und Error (leer bei eindeutiger Zuordnung).

    .NOTES
    Löst bewusst keine Ausnahme aus, damit Stapelläufe nur den betroffenen Member als Failed markieren und weiterlaufen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [object[]] $TenantGroup,

        [string] $ConfigurationPath = ''
    )

    # Alle konfigurierten Gruppen nach Domänenname oder Tenant-GUID des Members durchsuchen.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $memberGuid = [guid]::Empty
    $hasMemberGuid = [guid]::TryParse($MemberTenantId, [ref] $memberGuid)
    $found = [System.Collections.Generic.List[object]]::new()

    foreach ($group in $TenantGroup) {
        foreach ($entry in @($group.Entries)) {
            $entryGuid = [guid]::Empty
            $sameDomain = [bool] $entry.TenantPrimaryDomain -and
                [string]::Equals($entry.TenantPrimaryDomain, $MemberFqdn, $comparison)
            $sameId = $hasMemberGuid -and
                [guid]::TryParse($entry.TenantId, [ref] $entryGuid) -and
                $entryGuid -eq $memberGuid

            if ($sameDomain -or $sameId) {
                $found.Add($group)
                break
            }
        }
    }

    if ($found.Count -eq 1) {
        return [pscustomobject]@{ Group = $found[0].Name; Prefix = $found[0].Prefix; Error = '' }
    }

    # Fehlende oder mehrdeutige Gruppenzugehörigkeit als fachlichen Konfigurationsfehler zurückmelden.
    $where = if ($ConfigurationPath) { "der Konfiguration '$ConfigurationPath'" } else { 'der Konfiguration' }

    if ($found.Count -eq 0) {
        $known = @($TenantGroup | ForEach-Object { $_.Name }) -join ', '
        $message = (
            "Der Member '$MemberFqdn' steht in keiner Tenant-Gruppe ($known) $where. Die Gruppe wird nicht " +
            'geraten; ohne Gruppe gibt es kein Template-Präfix.'
        )
    }
    else {
        $names = @($found | ForEach-Object { $_.Name }) -join ', '
        $message = (
            "Der Member '$MemberFqdn' steht in mehreren Tenant-Gruppen ($names) $where. Ein Member gehört genau " +
            'einer Gruppe an; die Gruppe wird nicht geraten.'
        )
    }

    return [pscustomobject]@{ Group = ''; Prefix = ''; Error = $message }
}

function Get-GovernedTenantList {
    <#
    .SYNOPSIS
    Erstellt die deduplizierte Liste zu verarbeitender Member-FQDNs aus Kommandozeile und/oder Konfigurationsdatei.

    .DESCRIPTION
    Diese Vorprüfungsfunktion ermittelt für Invoke-GovernanceRelationship.ps1, Compare-GovernanceRelationship.ps1,
    New-GovernanceRelationshipRequest.ps1, Find-GovernanceRelationshipCandidate.ps1 sowie die beiden fokussierten
    Onboarding-Skripte die Ziel-Member. Sind sowohl
    -GovernedTenantFqdn als auch -ConfigurationPath angegeben, prüft sie, dass jeder angeforderte Member in der
    Konfiguration enthalten ist. Sie liest nur lokal, ruft Microsoft Graph nicht auf und bricht ab, wenn kein Member
    ermittelt werden konnte.

    .PARAMETER GovernedTenantFqdn
    Optional explizit angegebene Member-FQDNs.

    .PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants zur Validierung der Konfigurationsdatei.

    .OUTPUTS
    System.String[]. Die eindeutigen Member-FQDNs in stabiler Reihenfolge; Aufruf immer mit @(...).

    .NOTES
    Filtert Leerwerte und Dubletten fallunabhängig aus.
    #>
    param(
        [string[]] $GovernedTenantFqdn = @(),

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $requested = [System.Collections.Generic.List[string]]::new()
    $requestedSet = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $configured = [System.Collections.Generic.List[string]]::new()
    $configuredSet = [System.Collections.Generic.HashSet[string]]::new($comparer)

    # Übergebene Member-FQDNs bereinigen und optional alle konfigurierten Member aus der JSON-Datei lesen.
    foreach ($fqdn in @($GovernedTenantFqdn)) {
        if (-not [string]::IsNullOrWhiteSpace($fqdn) -and $requestedSet.Add($fqdn.Trim())) {
            $requested.Add($fqdn.Trim())
        }
    }

    if ($ConfigurationPath) {
        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $groups = @($configuration.PSObject.Properties | Where-Object { $_.Name -like 'tenantGroup*' })

        foreach ($group in $groups) {
            foreach ($entry in @($group.Value)) {
                $domain = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantPrimaryDomain')).Trim()

                if ($domain -and $configuredSet.Add($domain)) {
                    $configured.Add($domain)
                }
            }
        }
    }

    # Schnittmenge bzw. Auswahl prüfen und leere Gesamtliste abweisen.
    if ($ConfigurationPath -and $requested.Count -gt 0) {
        foreach ($fqdn in $requested) {
            if (-not $configuredSet.Contains($fqdn)) {
                throw "Der Member '$fqdn' steht nicht in der Konfiguration: $ConfigurationPath"
            }
        }

        $selected = $requested
    }
    elseif ($ConfigurationPath) {
        $selected = $configured
    }
    else {
        $selected = $requested
    }

    if ($selected.Count -eq 0) {
        throw 'Es ist kein Member angegeben. Verwenden Sie -GovernedTenantFqdn oder eine -ConfigurationPath mit Einträgen.'
    }

    $selected
}

function Assert-MemberLimit {
    <#
    .SYNOPSIS
    Stellt vor dem Start der Engine sicher, dass ein einzelner Lauf höchstens die zulässige Anzahl an Membern umfasst.

    .DESCRIPTION
    Da alle Tokens im Arbeitsspeicher einer einzigen Engine-Sitzung verbleiben und nicht erneuert werden, begrenzt diese
    Schutzfunktion Stapelläufe auf maximal 20 Member je Ausführung. Sie wird vor Import-GovernanceEngine und vor jeder
    Anmeldung aufgerufen, arbeitet rein lokal ohne Microsoft-Graph-Aufruf und bricht bei Überschreitung sofort ab.

    .PARAMETER Member
    Die geplante Liste von Member-Bezeichnern.

    .PARAMETER Maximum
    Zulässige Höchstzahl je Lauf (Standard: 20).

    .OUTPUTS
    Kein Rückgabewert. Löst bei mehr als Maximum Einträgen eine Ausnahme aus.

    .NOTES
    Schützt lange Stapelläufe vor dem Ablaufen des Master001-Tokens mitten im Durchlauf.
    #>
    param(
        [string[]] $Member = @(),

        [int] $Maximum = $script:MaximumMembersPerRun
    )

    $count = @($Member).Count

    if ($count -gt $Maximum) {
        throw (
            "Es sind $count Member angegeben; ein Lauf bearbeitet höchstens $Maximum. Alle Tokens des Laufs " +
            'bleiben bis zum Ende im Arbeitsspeicher (es wird nichts auf die Festplatte geschrieben), und ihre ' +
            'Gültigkeit ist begrenzt. Bitte die Member auf mehrere Läufe aufteilen.'
        )
    }
}

# ---------------------------------------------------------------------------
# Versionsauswertung und Abfrage verwalteter Governance Policy Templates
# ---------------------------------------------------------------------------

function Get-GovernanceTemplateAssignmentCollection {
    <#
    .SYNOPSIS
    Prüft und normalisiert eine optionale Zuweisungssammlung aus einem Governance-Policy-Template.

    .DESCRIPTION
    Diese rein lesende Hilfsfunktion unterscheidet eine vom Microsoft-Graph-Endpunkt gelieferte leere Sammlung von
    einer fehlenden oder ungültigen Eigenschaft. Gültige Einzelobjekte und Sammlungen werden unverändert als Array
    zurückgegeben. Fehlt die Eigenschaft, ist sie null oder hat sie einen unerwarteten elementaren Typ, bleibt die
    Sammlung leer und der Verfügbarkeitszustand beschreibt den Unterschied für Automation und Konsole.

    .PARAMETER InputObject
    Das rohe Governance-Policy-Template aus Microsoft Graph.

    .PARAMETER Name
    Der Name der zu prüfenden Zuweisungseigenschaft.

    .OUTPUTS
    PSCustomObject mit Items, Available, State und Issue. State ist Available, Unavailable oder Malformed.

    .NOTES
    Die Funktion ruft Microsoft Graph nicht auf und verändert weder das rohe Template noch die enthaltenen Objekte.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Name
    )

    $exists = $false
    $rawValue = $null

    if ($null -ne $InputObject) {
        if ($InputObject -is [System.Collections.IDictionary]) {
            $exists = $InputObject.Contains($Name)

            if ($exists) {
                $rawValue = $InputObject[$Name]
            }
        }
        else {
            $property = $InputObject.PSObject.Properties[$Name]

            if ($null -ne $property) {
                $exists = $true
                $rawValue = $property.Value
            }
        }
    }

    if (-not $exists -or $null -eq $rawValue) {
        return [pscustomobject]@{
            Items     = [object[]] @()
            Available = $false
            State     = 'Unavailable'
            Issue     = 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
        }
    }

    if ($rawValue -is [string] -or $rawValue -is [System.ValueType]) {
        return [pscustomobject]@{
            Items     = [object[]] @()
            Available = $false
            State     = 'Malformed'
            Issue     = 'Die Eigenschaft enthält Daten im unerwarteten Format.'
        }
    }

    $items = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in @($rawValue)) {
        if ($null -eq $entry -or $entry -is [string] -or $entry -is [System.ValueType]) {
            return [pscustomobject]@{
                Items     = [object[]] @()
                Available = $false
                State     = 'Malformed'
                Issue     = 'Die Eigenschaft enthält mindestens einen ungültigen Eintrag.'
            }
        }

        $items.Add($entry)
    }

    return [pscustomobject]@{
        Items     = [object[]] $items.ToArray()
        Available = $true
        State     = 'Available'
        Issue     = ''
    }
}

function ConvertTo-GovernanceVersion {
    <#
    .SYNOPSIS
    Wandelt eine Template- oder Snapshot-Versionsangabe einheitlich in ein System.Version-Objekt um.

    .DESCRIPTION
    Microsoft Graph liefert Template-Versionen teils als einfache Zahl (1, '3') und teils mit Punkt ('1.0'). Diese
    reine Konvertierungsfunktion normiert ganzzahlige Texte um '.0', damit Master001-Templates und Member-Snapshots
    identisch interpretiert werden. Sie ruft Microsoft Graph nicht auf und gibt bei unlesbaren Werten $null zurück.

    .PARAMETER Value
    Der rohe Versionswert aus einem Template oder policySnapshot. Darf $null sein.

    .OUTPUTS
    System.Version oder $null bei leerer oder ungültiger Versionsangabe.

    .NOTES
    Basis für ConvertTo-TemplateVersionNumber.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    $text = ([string] $Value).Trim()

    if ($text.Length -eq 0) {
        return $null
    }

    if ($text -notmatch '\.') {
        $text += '.0'
    }

    $version = $null

    if ([version]::TryParse($text, [ref] $version)) {
        return $version
    }

    return $null
}

function ConvertTo-TemplateVersionNumber {
    <#
    .SYNOPSIS
    Überführt eine Template- oder Snapshot-Version in eine ganze Hauptversionsnummer oder $null.

    .DESCRIPTION
    Diese Konvertierungsfunktion stellt beim Lesen von Master001-Templates, Beziehungs-Snapshots und Requests sicher,
    dass nur ganzzahlige Hauptversionen (z. B. 1 oder 1.0 -> 1) akzeptiert werden. Nachkommaanteile wie 1.5 oder Texte
    ergeben $null. Sie arbeitet rein rechnerisch im Speicher ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Value
    Der auszuwertende Versionswert aus Microsoft Graph. Darf $null sein.

    .OUTPUTS
    System.Nullable[System.Int32]. Die ganzzahlige Hauptversion oder $null.

    .NOTES
    Nicht ganzzahlige Versionen lösen in Get-ManagedTemplate eine Warnung aus und gelten beim Vergleich als abweichend.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    $version = ConvertTo-GovernanceVersion -Value $Value

    if ($null -eq $version -or $version.Minor -ne 0 -or $version.Build -gt 0 -or $version.Revision -gt 0) {
        return $null
    }

    return [int] $version.Major
}

function Get-VersionText {
    <#
    .SYNOPSIS
    Formatiert eine gelesene Versionsnummer für Meldungen oder liefert bei fehlendem Wert das Wort unbekannt.

    .DESCRIPTION
    Diese reine Hilfsfunktion sorgt in allen Protokoll-, Rahmen- und Vergleichsmeldungen für eine konsistente Darstellung
    von Template- und Snapshot-Versionen ohne leere Platzhalter. Sie arbeitet lokal ohne Microsoft-Graph-Aufruf.

    .PARAMETER Value
    Die darzustellende Versionsnummer oder $null.

    .OUTPUTS
    System.String. Die Versionsziffer als Text oder unbekannt.

    .NOTES
    Keine Seiteneffekte.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return 'unbekannt'
    }

    return [string] $Value
}

function Test-VersionEqual {
    <#
    .SYNOPSIS
    Vergleicht die ganzzahlige Version eines Master001-Templates mit der Snapshot-Version einer aktiven Beziehung.

    .DESCRIPTION
    Diese reine Vergleichsfunktion entscheidet in Get-ReconciliationPlan und Find-ActiveRelationship, ob eine Beziehung
    aktuell (Current) oder veraltet (Stale) ist. Fehlt auf mindestens einer Seite eine gültige Zahl ($null), liefert sie
    stets $false, damit veraltete oder unvollständige Snapshots sicher als Stale erkannt werden. Kein Graph-Aufruf.

    .PARAMETER Left
    Erster Versionswert (z. B. Snapshot-Version der Beziehung).

    .PARAMETER Right
    Zweiter Versionswert (z. B. aktuelle Version des Templates in Master001).

    .OUTPUTS
    System.Boolean. $true bei exakt gleicher ganzer Zahl, andernfalls $false.

    .NOTES
    Verhindert, dass zwei fehlende Versionen ($null -eq $null) fälschlich als aktuell gewertet werden.
    #>
    param(
        [AllowNull()]
        [object] $Left,

        [AllowNull()]
        [object] $Right
    )

    if ($null -eq $Left -or $null -eq $Right) {
        return $false
    }

    return [int] $Left -eq [int] $Right
}

function Get-ManagedTemplate {
    <#
    .SYNOPSIS
    Liest Policy Templates aus Master001 einmal und filtert die verwalteten Templates der angegebenen Präfixe.

    .DESCRIPTION
    Diese rein lesende Abfragefunktion ruft innerhalb der Master001-Sitzung genau einmal GET
    /v1.0/directory/tenantGovernance/governancePolicyTemplates (alle Seiten) auf, registriert enthaltene Rollen-IDs für
    GDAP-Delegationen und liefert alle Templates, deren Name zu einem der angeforderten Muster
    <Präfix>-Tier<n>-<nn> passt. Die vollständige Graph-Antwort wird lokal einmal nach allen Präfixen klassifiziert und
    je Präfix numerisch sortiert. Das Systemtemplate default, Templates anderer Gruppen, abweichende Namen und
    verwaltete Namen ohne gültige Template-ID werden ausgefiltert und optional in Statistic sowie AllTemplate erfasst.
    Der Zustand in Master001 bleibt unverändert.

    .PARAMETER Prefix
    Ein oder mehrere gesuchte Gruppenpräfixe (Bnk, Atr oder Rss in den Operatorabläufen).

    .PARAMETER Statistic
    Optionale Hashtable, die mit Managed, OtherGroup, UnmanagedPrefix, DefaultSkipped und Malformed befüllt wird.

    .PARAMETER AllTemplate
    Optionale Liste, die mit Id und DisplayName sämtlicher gelesener Templates in Master001 gefüllt wird (für Orphan-Abgrenzung).

    .PARAMETER Template
    Optionale bereits geladene Rohsammlung für reine In-Memory-Klassifizierung. Ohne Angabe wird Microsoft Graph einmal gelesen.

    .OUTPUTS
    PSCustomObject je verwaltetem Template mit stabilen Zusammenfassungsfeldern, Verfügbarkeitszustand beider
    Zuweisungssammlungen, unveränderten verschachtelten Graph-Sammlungen und dem vollständigen OriginalObject.

    .NOTES
    Erfordert eine aktive Master001-Sitzung mit der Berechtigung TenantGovernance-PolicyTemplate.Read.All.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]] $Prefix,

        [hashtable] $Statistic,

        [System.Collections.Generic.List[object]] $AllTemplate,

        [object[]] $Template
    )

    Assert-SessionKind -Kind Master -Operation 'Get-ManagedTemplate'

    $prefixes = [System.Collections.Generic.List[string]]::new()
    $prefixSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($candidatePrefix in @($Prefix)) {
        $normalizedPrefix = ([string] $candidatePrefix).Trim()

        if (-not [string]::IsNullOrWhiteSpace($normalizedPrefix) -and $prefixSet.Add($normalizedPrefix)) {
            $prefixes.Add($normalizedPrefix)
        }
    }

    if ($prefixes.Count -eq 0) {
        throw 'Es wurde kein Template-Präfix angegeben.'
    }

    # Ein einzelnes Namensmuster für alle Zielpräfixe kulturunabhängig vorbereiten.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $prefixPattern = @($prefixes | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $nameRegex = [regex]::new(
        ('^(?<Prefix>{0})-Tier(?<Tier>[0-9]+)-(?<Part>[0-9]+)$' -f $prefixPattern),
        $options
    )
    $managedByPrefix = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($targetPrefix in $prefixes) {
        $managedByPrefix[$targetPrefix] = [System.Collections.Generic.List[object]]::new()
    }

    $otherGroup = 0
    $unmanagedPrefix = 0
    $defaultSkipped = 0
    $malformed = 0
    $rawTemplates = if ($PSBoundParameters.ContainsKey('Template')) {
        @($Template | Where-Object { $null -ne $_ })
    }
    else {
        @(Get-GraphCollection -Uri $script:PolicyTemplatesEndpoint)
    }

    # Alle Policy Templates einmal lesen, Rollen-IDs merken und lokal nach den Zielpräfixen klassifizieren.
    foreach ($item in @($rawTemplates)) {
        $id = [string] (Get-SafeProperty -InputObject $item -Name 'id')
        $name = [string] (Get-SafeProperty -InputObject $item -Name 'displayName')

        Register-SnapshotRoleId -Snapshot $item

        if ($PSBoundParameters.ContainsKey('AllTemplate')) {
            $AllTemplate.Add([pscustomobject]@{ Id = $id; DisplayName = $name })
        }

        if ([string]::Equals($id, $script:DefaultTemplateId, $comparison)) {
            $defaultSkipped++
            continue
        }

        $match = $nameRegex.Match($name)
        $tier = 0
        $part = 0
        $isManaged = $match.Success -and
            [int]::TryParse($match.Groups['Tier'].Value, [ref] $tier) -and
            [int]::TryParse($match.Groups['Part'].Value, [ref] $part)

        if (-not $isManaged) {
            $matchingPrefix = @(
                $prefixes | Where-Object { $name.StartsWith($_, $comparison) }
            ) | Select-Object -First 1

            if ($null -ne $matchingPrefix) {
                $unmanagedPrefix++
                Write-Log -Level WARN -Message (
                    "Nicht verwaltet: Das Template '$name' (ID $id) beginnt mit dem Präfix '$matchingPrefix', passt aber " +
                    "nicht zum Muster '${matchingPrefix}-Tier<n>-<nn>' und wird ignoriert."
                )
            }
            else {
                $otherGroup++
            }

            continue
        }

        if ($id -notmatch $script:SafeIdPattern) {
            $malformed++
            Write-Log -Level WARN -Message (
                "Fehlerhafte Template-Daten: Das verwaltete Template '$name' besitzt keine gültige Template-ID " +
                "'$id' und wird nicht als normales Ergebnis ausgegeben."
            )
            continue
        }

        $rawVersion = Get-SafeProperty -InputObject $item -Name 'version'
        $version = ConvertTo-TemplateVersionNumber -Value $rawVersion

        if ($null -eq $version) {
            Write-Log -Level WARN -Message (
                "Template '$name' (ID $id): Die Version '$([string] $rawVersion)' ist keine ganze Zahl und bleibt leer."
            )
        }

        # Graph liefert die vollständigen Zuweisungen bereits im Template. Die Sammlungen bleiben unverändert am
        # Ergebnisobjekt; der separate Verfügbarkeitszustand unterscheidet leere von nicht gelieferten oder ungültigen Daten.
        $roleCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $item -Name 'delegatedAdministrationRoleAssignments'
        $applicationCollection = Get-GovernanceTemplateAssignmentCollection -InputObject $item -Name 'multiTenantApplicationsToProvision'
        $roleAssignments = @($roleCollection.Items)
        $applicationAssignments = @($applicationCollection.Items)

        if (-not $roleCollection.Available) {
            Write-Log -Level WARN -Message (
                "Template '$name' (ID $id): Rollenzuweisungen sind $($roleCollection.State): $($roleCollection.Issue)"
            )
        }

        if (-not $applicationCollection.Available) {
            Write-Log -Level WARN -Message (
                "Template '$name' (ID $id): Anwendungszuweisungen sind $($applicationCollection.State): $($applicationCollection.Issue)"
            )
        }

        $matchedPrefix = [string] $match.Groups['Prefix'].Value
        $managedByPrefix[$matchedPrefix].Add([pscustomobject]@{
                Id                                     = $id
                DisplayName                            = $name
                Description                            = Get-SafeProperty -InputObject $item -Name 'description'
                Version                                = $version
                Tier                                   = $tier
                Part                                   = $part
                RoleCount                              = $roleAssignments.Count
                ApplicationCount                       = $applicationAssignments.Count
                RoleAssignmentsAvailable               = [bool] $roleCollection.Available
                RoleAssignmentsState                   = [string] $roleCollection.State
                RoleAssignmentsIssue                   = [string] $roleCollection.Issue
                ApplicationAssignmentsAvailable        = [bool] $applicationCollection.Available
                ApplicationAssignmentsState            = [string] $applicationCollection.State
                ApplicationAssignmentsIssue            = [string] $applicationCollection.Issue
                delegatedAdministrationRoleAssignments = $roleAssignments
                multiTenantApplicationsToProvision     = $applicationAssignments
                OriginalObject                         = $item
            })
    }

    # Optionale Statistik für Protokoll und Diagnose befüllen.
    if ($PSBoundParameters.ContainsKey('Statistic')) {
        $managedCount = 0

        foreach ($managedList in $managedByPrefix.Values) {
            $managedCount += $managedList.Count
        }

        $Statistic['Managed'] = $managedCount
        $Statistic['OtherGroup'] = $otherGroup
        $Statistic['UnmanagedPrefix'] = $unmanagedPrefix
        $Statistic['DefaultSkipped'] = $defaultSkipped
        $Statistic['Malformed'] = $malformed
    }

    foreach ($targetPrefix in $prefixes) {
        $managedByPrefix[$targetPrefix] |
            Sort-Object -Property Tier, Part, DisplayName, Id
    }
}

function Get-MasterGovernanceTemplate {
    <#
    .SYNOPSIS
    Liest verwaltete Policy Templates aus Master001 wahlweise für ein Präfix, einen Member oder alle Tenant-Gruppen.

    .DESCRIPTION
    Diese lesende Fachfunktion bedient Get-GovernanceTemplate.ps1 (Menüpunkt [2]) innerhalb einer aktiven
    Master001-Sitzung und verwendet ausschließlich Get-ManagedTemplate ohne Logikduplizierung. Bei angegebenem -Prefix
    klassifiziert sie genau dieses Präfix; bei genau einem -GovernedTenantFqdn und -ConfigurationPath löst sie zuerst
    die eindeutige Tenant-Gruppe des Members auf; ohne Filter klassifiziert sie alle Toolkit-Präfixe (Bnk, Atr, Rss).
    Alle ausgewählten Präfixe teilen genau einen vollständig paginierten Abruf von GET
    /v1.0/directory/tenantGovernance/governancePolicyTemplates. Sie verändert keinen Zustand.

    .PARAMETER Prefix
    Optionaler direkter Filter auf ein Gruppenpräfix (Bnk, Atr oder Rss).

    .PARAMETER GovernedTenantFqdn
    Optional genau ein Member-FQDN, dessen Gruppenpräfix über -ConfigurationPath aufgelöst wird. Darf nicht gemeinsam
    mit -Prefix verwendet werden.

    .PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json (erforderlich, wenn -GovernedTenantFqdn übergeben wird).

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants zur Prüfung einer angegebenen Konfigurationsdatei.

    .OUTPUTS
    PSCustomObject-Elemente im erweiterten Schema von Get-ManagedTemplate einschließlich Description,
    Verfügbarkeitszustand, beider verschachtelter Zuweisungssammlungen und des OriginalObject.

    .NOTES
    Behält die bisherigen Zusammenfassungsfelder bei und ergänzt Description, OriginalObject sowie unveränderte
    Graph-Zuweisungen für detaillierte Inspektion und Pipeline-Weiterverarbeitung.
    #>
    param(
        [string] $Prefix = '',

        [string[]] $GovernedTenantFqdn = @(),

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'Get-MasterGovernanceTemplate'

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

    # Zielpräfixe aus direktem Parameter, Member-Konfiguration oder allen Standardgruppen bestimmen.
    $prefixes = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($requestedPrefix)) {
        $prefixes.Add($requestedPrefix)
    }
    elseif ($requestedMembers.Count -eq 1) {
        if ([string]::IsNullOrWhiteSpace($ConfigurationPath)) {
            throw "Für die Ermittlung der Templates zu Member '$($requestedMembers[0])' ist -ConfigurationPath erforderlich."
        }

        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $groups = @(Get-TenantGroupList -Configuration $configuration)
        $memberId = [string] (Resolve-GovernanceTenantId -Tenant $requestedMembers[0])
        $resolved = Resolve-MemberTenantGroup -MemberFqdn $requestedMembers[0] -MemberTenantId $memberId -TenantGroup $groups -ConfigurationPath $ConfigurationPath

        if ($resolved.Error) {
            throw $resolved.Error
        }

        $prefixes.Add([string] $resolved.Prefix)
    }
    else {
        foreach ($configuredPrefix in $script:TenantGroupPrefixes.Values) {
            $prefixes.Add([string] $configuredPrefix)
        }
    }

    # Alle Zielpräfixe mit genau einem vollständig paginierten Graph-Abruf klassifizieren.
    Get-ManagedTemplate -Prefix $prefixes.ToArray()
}

function Set-PlanValue {
    <#
    .SYNOPSIS
    Setzt oder ergänzt eine Eigenschaft sicher auf einem PSObject unter aktivem StrictMode.

    .DESCRIPTION
    Diese Hilfsfunktion aktualisiert Felder auf Plan-, Beziehungs- oder Sitzungsobjekten (etwa TemplatesLoaded,
    NoTemplatesMessage oder FallbackWarnedRoles), auch wenn ein in Tests vereinfacht aufgebautes Objekt die Eigenschaft
    noch nicht besaß. Sie arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf.

    .PARAMETER Plan
    Das Zielobjekt, auf dem die Eigenschaft gesetzt oder angelegt wird.

    .PARAMETER Name
    Name der zu setzenden Eigenschaft.

    .PARAMETER Value
    Der zuzuweisende Wert. Darf $null sein.

    .OUTPUTS
    Kein Rückgabewert. Verändert die benannte Eigenschaft auf dem übergebenen Objekt.

    .NOTES
    Verhindert PropertyNotFoundException unter Set-StrictMode -Version Latest.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Plan.PSObject.Properties[$Name]) {
        $Plan | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $Plan.$Name = $Value
    }
}

function Invoke-TemplateDiscovery {
    <#
    .SYNOPSIS
    Ermittelt in Master001 vor der ersten Member-Anmeldung die verwalteten Templates jeder benötigten Tenant-Gruppe.

    .DESCRIPTION
    Diese rein lesende Discovery-Funktion wird in Invoke-HandshakeBatch (und in fokussierten Vergleichsläufen) innerhalb
    der Master001-Sitzung ausgeführt. Sie übernimmt je Member die Gruppenzuordnung aus Assignment, liest jedes benötigte
    Präfix höchstens einmal über Get-ManagedTemplate aus Microsoft Graph, gibt den Plan über Write-TemplatePlan aus und
    befüllt Group, Prefix, Templates, KnownTemplates, TemplatesLoaded sowie bei fehlenden Templates Error bzw. im Modus
    reconciliation NoTemplatesMessage. Ein Graph-Lesefehler in Master001 bricht den Lauf vor der ersten Member-Anmeldung ab.

    .PARAMETER Plan
    Die Member-Pläne aus Get-MemberPlan. Darf leer sein.

    .PARAMETER Assignment
    Wörterbuch (MemberFqdn -> Ergebnis aus Resolve-MemberTenantGroup) mit Group, Prefix und Error.

    .OUTPUTS
    Kein direkter Rückgabewert. Reichert die übergebenen Plan-Objekte mit den ermittelten Template-Daten an.

    .NOTES
    Setzt TemplatesLoaded nur dann auf $true, wenn Master001 mindestens ein Template geliefert hat (Schutz gegen falsche Orphan-Erkennung).
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Plan,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Assignment
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-TemplateDiscovery'

    $discoveryByPrefix = @{}

    # Jeden fehlerfreien Member-Plan mit den einmalig je Präfix aus Master001 geladenen Templates anreichern.
    foreach ($memberPlan in $Plan) {
        if ($null -eq $memberPlan -or $memberPlan.Error) {
            continue
        }

        $memberFqdn = [string] $memberPlan.MemberFqdn

        if (-not $Assignment.Contains($memberFqdn)) {
            throw "Für den Member '$memberFqdn' liegt keine Zuordnung zu einer Tenant-Gruppe vor."
        }

        $resolved = $Assignment[$memberFqdn]

        if ($resolved.Error) {
            $memberPlan.Error = [string] $resolved.Error
            Write-Log -Level WARN -Message "${memberFqdn}: $($memberPlan.Error)"
            continue
        }

        $group = [string] $resolved.Group
        $prefix = [string] $resolved.Prefix

        if (-not $discoveryByPrefix.ContainsKey($prefix)) {
            $statistic = @{}
            $allTemplates = [System.Collections.Generic.List[object]]::new()
            $found = @(Get-ManagedTemplate -Prefix $prefix -Statistic $statistic -AllTemplate $allTemplates)
            $discoveryByPrefix[$prefix] = [pscustomobject]@{
                Template  = $found
                Statistic = $statistic
                All       = $allTemplates.ToArray()
            }
        }

        $discovery = $discoveryByPrefix[$prefix]
        $planParameters = @{
            Member    = $memberFqdn
            Group     = $group
            Prefix    = $prefix
            Template  = $discovery.Template
            Statistic = $discovery.Statistic
        }
        Write-TemplatePlan @planParameters

        $memberPlan.Group = $group
        $memberPlan.Prefix = $prefix
        $memberPlan.KnownTemplates = $discovery.All
        $loaded = ($discovery.All.Count -gt 0)
        Set-PlanValue -Plan $memberPlan -Name 'TemplatesLoaded' -Value $loaded

        if (-not $loaded) {
            Write-Log -Level WARN -Message (
                "${memberFqdn}: Der Master hat kein einziges Template geliefert (auch nicht default). Verwaiste und leere " +
                'Beziehungen werden deshalb nicht zum Beenden angeboten.'
            )
        }

        # Ohne verwaltete Templates im Modus onboarding sofort Failed setzen; bei reconciliation das spätere Beenden ermöglichen.
        if ($discovery.Template.Count -eq 0) {
            $noTemplates = (
                "Für die Tenant-Gruppe $group (Präfix $prefix) wurden keine Templates gefunden. " +
                'Zuerst New-GovernancePolicyTemplate.ps1 ausführen.'
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $noTemplates"

            if ($loaded -and [string] $memberPlan.Mode -eq 'reconciliation') {
                Set-PlanValue -Plan $memberPlan -Name 'NoTemplatesMessage' -Value $noTemplates
            }
            else {
                $memberPlan.Error = $noTemplates
            }

            continue
        }

        $memberPlan.Templates = $discovery.Template
    }
}
