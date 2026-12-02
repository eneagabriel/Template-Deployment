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
                [pscustomobject]@{
                    TenantPrimaryDomain = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantPrimaryDomain')).Trim()
                    TenantId            = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantId')).Trim()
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
    Liest alle Policy Templates aus Master001 über Microsoft Graph und filtert die verwalteten Templates eines Präfixes.

    .DESCRIPTION
    Diese rein lesende Abfragefunktion ruft innerhalb der Master001-Sitzung GET
    /v1.0/directory/tenantGovernance/governancePolicyTemplates (alle Seiten) auf, registriert enthaltene Rollen-IDs für
    GDAP-Delegationen und liefert alle Templates, deren Name zum Muster <Präfix>-Tier<n>-<nn> passt, numerisch sortiert
    nach Tier und Teilnummer. Das Systemtemplate default sowie Templates anderer Gruppen oder abweichender Namen werden
    ausgefiltert und optional in Statistic sowie AllTemplate erfasst. Der Zustand in Master001 bleibt unverändert.

    .PARAMETER Prefix
    Das gesuchte Gruppenpräfix (Bnk, Atr oder Rss).

    .PARAMETER Statistic
    Optionale Hashtable, die mit den Zählwerten Managed, OtherGroup, UnmanagedPrefix und DefaultSkipped gefüllt wird.

    .PARAMETER AllTemplate
    Optionale Liste, die mit Id und DisplayName sämtlicher gelesener Templates in Master001 gefüllt wird (für Orphan-Abgrenzung).

    .OUTPUTS
    PSCustomObject je verwaltetem Template mit Id, DisplayName, Version, Tier, Part, RoleCount, ApplicationCount
    sowie den unveränderten Graph-Sammlungen delegatedAdministrationRoleAssignments und
    multiTenantApplicationsToProvision.

    .NOTES
    Erfordert eine aktive Master001-Sitzung mit der Berechtigung TenantGovernance-PolicyTemplate.Read.All.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Prefix,

        [hashtable] $Statistic,

        [System.Collections.Generic.List[object]] $AllTemplate
    )

    Assert-SessionKind -Kind Master -Operation 'Get-ManagedTemplate'

    # Namensmuster <Präfix>-Tier<n>-<nn> kulturunabhängig vorbereiten.
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $nameRegex = [regex]::new(('^{0}-Tier([0-9]+)-([0-9]+)$' -f [regex]::Escape($Prefix)), $options)
    $managed = [System.Collections.Generic.List[object]]::new()
    $otherGroup = 0
    $unmanagedPrefix = 0
    $defaultSkipped = 0

    # Alle Policy Templates aus Master001 abrufen, Rollen-IDs merken und nach Muster klassifizieren.
    foreach ($item in @(Get-GraphCollection -Uri $script:PolicyTemplatesEndpoint)) {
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
            [int]::TryParse($match.Groups[1].Value, [ref] $tier) -and
            [int]::TryParse($match.Groups[2].Value, [ref] $part)

        if (-not $isManaged) {
            if ($name.StartsWith($Prefix, $comparison)) {
                $unmanagedPrefix++
                Write-Log -Level WARN -Message (
                    "Nicht verwaltet: Das Template '$name' (ID $id) beginnt mit dem Präfix '$Prefix', passt aber " +
                    "nicht zum Muster '${Prefix}-Tier<n>-<nn>' und wird ignoriert."
                )
            }
            else {
                $otherGroup++
            }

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
        # Ergebnisobjekt, damit Konsole, Automation und spätere Fachfunktionen dieselben Rollen und Anwendungen sehen.
        $roleAssignments = @(Get-SafeArray -InputObject $item -Name 'delegatedAdministrationRoleAssignments')
        $applicationAssignments = @(Get-SafeArray -InputObject $item -Name 'multiTenantApplicationsToProvision')
        $managed.Add([pscustomobject]@{
                Id                                     = $id
                DisplayName                            = $name
                Version                                = $version
                Tier                                   = $tier
                Part                                   = $part
                RoleCount                              = $roleAssignments.Count
                ApplicationCount                       = $applicationAssignments.Count
                delegatedAdministrationRoleAssignments = $roleAssignments
                multiTenantApplicationsToProvision     = $applicationAssignments
            })
    }

    # Optionale Statistik für Protokoll und Diagnose befüllen und sortiert zurückgeben.
    if ($PSBoundParameters.ContainsKey('Statistic')) {
        $Statistic['Managed'] = $managed.Count
        $Statistic['OtherGroup'] = $otherGroup
        $Statistic['UnmanagedPrefix'] = $unmanagedPrefix
        $Statistic['DefaultSkipped'] = $defaultSkipped
    }

    $managed | Sort-Object -Property Tier, Part, DisplayName, Id
}

function Get-MasterGovernanceTemplate {
    <#
    .SYNOPSIS
    Liest verwaltete Policy Templates aus Master001 wahlweise für ein Präfix, einen Member oder alle Tenant-Gruppen.

    .DESCRIPTION
    Diese lesende Fachfunktion bedient Get-GovernanceTemplate.ps1 (Menüpunkt [2]) innerhalb einer aktiven
    Master001-Sitzung und verwendet ausschließlich Get-ManagedTemplate ohne Logikduplizierung. Bei angegebenem -Prefix
    liest sie genau dieses Präfix; bei angegebenem -GovernedTenantFqdn und -ConfigurationPath löst sie zuerst die
    eindeutige Tenant-Gruppe des Members auf; ohne Filter liest sie die verwalteten Templates aller konfigurierten
    Gruppenpräfixe (Bnk, Atr, Rss). Sie greift nur lesend auf GET /v1.0/directory/tenantGovernance/governancePolicyTemplates
    zu und verändert keinen Zustand.

    .PARAMETER Prefix
    Optionaler direkter Filter auf ein Gruppenpräfix (Bnk, Atr oder Rss).

    .PARAMETER GovernedTenantFqdn
    Optionaler Member-FQDN, dessen Gruppenpräfix über -ConfigurationPath aufgelöst wird.

    .PARAMETER ConfigurationPath
    Optionaler Pfad zu governanceRelationships.json (erforderlich, wenn -GovernedTenantFqdn übergeben wird).

    .PARAMETER GoverningTenantFqdn
    Der FQDN des Master001-Tenants zur Prüfung einer angegebenen Konfigurationsdatei.

    .OUTPUTS
    PSCustomObject-Elemente im Schema von Get-ManagedTemplate einschließlich beider verschachtelter
    Zuweisungssammlungen aus Microsoft Graph.

    .NOTES
    Behält die bisherigen Zusammenfassungsfelder bei und ergänzt die unveränderten Graph-Zuweisungen für detaillierte
    Inspektion und Pipeline-Weiterverarbeitung.
    #>
    param(
        [string] $Prefix = '',

        [string] $GovernedTenantFqdn = '',

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'Get-MasterGovernanceTemplate'

    # Zielpräfixe aus direktem Parameter, Member-Konfiguration oder allen Standardgruppen bestimmen.
    $prefixes = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($Prefix)) {
        $prefixes.Add($Prefix.Trim())
    }
    elseif (-not [string]::IsNullOrWhiteSpace($GovernedTenantFqdn)) {
        if ([string]::IsNullOrWhiteSpace($ConfigurationPath)) {
            throw "Für die Ermittlung der Templates zu Member '$GovernedTenantFqdn' ist -ConfigurationPath erforderlich."
        }

        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $groups = @(Get-TenantGroupList -Configuration $configuration)
        $memberId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)
        $resolved = Resolve-MemberTenantGroup -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberId -TenantGroup $groups -ConfigurationPath $ConfigurationPath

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

    # Verwaltete Templates je Zielpräfix über Get-ManagedTemplate aus Master001 abrufen.
    foreach ($targetPrefix in $prefixes) {
        foreach ($template in @(Get-ManagedTemplate -Prefix $targetPrefix)) {
            $template
        }
    }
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
