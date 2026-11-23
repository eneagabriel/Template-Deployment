#Requires -Version 7.6

<#
.SYNOPSIS
    Phase 1 des Governance-Handshakes in einem Prozess: Der Member (Governed Tenant) sendet eine
    Governance-Einladung an den Master (Governing Tenant).

.DESCRIPTION
    Die Verwendung der AzureApiEngine steht unter dem Vorbehalt der schriftlichen Freigabe durch Lennart.

    Der Handshake zwischen Master (Governing Tenant) und Member (Governed Tenant) besteht aus drei Schritten:
      1. Der Member sendet eine Governance-Einladung an den Master.
      2. Der Master antwortet mit einem Governance Request, der ein Policy Template trägt.
      3. Der Member nimmt den Request an; danach besteht die Governance-Beziehung.

    Dieses Skript setzt Phase 1 um und endet vor dem Erzeugen des Governance Requests. Phase 2 (Request des
    Masters, Annahme durch den Member, Abgleich der Beziehungen) ist nicht umgesetzt. Die Stelle dafür ist in der
    Member-Sitzung markiert (Kommentar PHASE-2-ERWEITERUNGSPUNKT in Invoke-MemberPhase1), damit Phase 2 ohne zweite
    Member-Anmeldung auskommt.

    Das Skript ist der einzige Produktiveinstieg: ein Skript, ein Terminal, eine Engine. Anmeldung und alle
    Microsoft-Graph-Aufrufe (v1.0) laufen über die AzureApiEngine, die einmal gestartet und im finally-Block
    gestoppt und freigegeben wird. Alle Tokens bleiben im Arbeitsspeicher. Es gibt weder ein zweites Fenster noch
    Statusdateien oder Laufordner; Tokens werden nie auf die Festplatte, in die Logdatei oder in Fehlermeldungen
    geschrieben.

    Ablauf:
      1. Parameter prüfen, Member-Liste bilden (höchstens 20 Member je Lauf), Engine-Modul prüfen und laden. Die
         Zeile #Requires -Version 7.6 stoppt jede ältere PowerShell-Version, auch Windows PowerShell 5.1.
      2. Die Tenant-IDs aller Tenants zuerst auflösen (Resolve-AzureTenantId).
      3. Am Master anmelden (Browser). Das Konto wählt der Operator; es gibt keine Konto-Vorgaben. Vor dem ersten
         Graph-Aufruf wird geprüft: Tenant-ID, delegiertes Token, alle erforderlichen Scopes.
      4. Rolle im Master verwenden oder per PIM aktivieren (feste Reihenfolge, siehe unten). Nach einer Aktivierung
         meldet das Skript ein zweites Mal an, damit das Token die Rolle im Claim wids enthält.
      5. Je Member Tenant-ID und Modus bestimmen (nur lesend):
         onboarding     Zwischen Master und Member besteht keine aktive Beziehung. Der Member sendet eine
                        Einladung.
         reconciliation Es besteht mindestens eine aktive Beziehung (status active). Es wird keine Einladung
                        gesendet; Anmeldung und Rolle werden bestätigt (Status Ready), die Annahme folgt in Phase 2.
         Der Verwaltungsfilter für Phase 2 (Test-ManagedRelationship: nicht addOnTenant, nicht Template default,
         status active) beeinflusst den Modus nicht.
      6. Nur wenn mindestens ein Member im Modus onboarding ist: Einstellung canReceiveInvitations des Masters
         lesen. Ist sie aus, bricht das Skript vor der ersten Member-Anmeldung ab. Ein Fehler beim Master
         (Tenant-ID, Anmeldung, Rolle, Einladungseinstellung) beendet den Lauf mit einer Ausnahme, bevor ein Member
         bearbeitet wird. Eine nicht auflösbare Tenant-ID eines Members macht nur diesen Member zu Failed.
      7. Je Member nacheinander: Restlaufzeit des Master-Tokens prüfen (mindestens 15 Minuten), am Member anmelden,
         Rolle bereitstellen, Restlaufzeit des Member-Tokens prüfen, Einladung (eine gültige vorhandene
         wiederverwenden, sonst senden) und Bestätigung im Master über Graph (Backoff für die Propagation). Die
         Member-Sitzung bleibt bis zum Ende oder Fehlschlag dieses Members offen. Ein Fehler bei einem Member,
         auch ein geöffneter Schutzschalter der Engine, macht nur diesen Member zu Failed; der Stapel läuft weiter.

    Rolle je Tenant (Master und Member gleich, feste Reihenfolge, keine Rollenauswahl durch den Aufrufer):
      a. 'Tenant Governance Administrator' aktiv: verwenden.
      b. 'Tenant Governance Administrator' berechtigt (eligible): per PIM aktivieren (selfActivate).
      c. 'Global Administrator' aktiv: verwenden und warnen, dass auf Global Administrator zurückgegriffen wurde.
      d. 'Global Administrator' berechtigt: aktivieren und warnen, dass auf Global Administrator zurückgegriffen
         wurde.
      e. Keine der Rollen: Abbruch mit Konto, Tenant und beiden Rollennamen.
    Sind beide Rollen nur berechtigt, wird 'Tenant Governance Administrator' aktiviert. Die Rollen-IDs werden zur
    Laufzeit über den Anzeigenamen ermittelt.

    Sitzungen: Die Master-Sitzung bleibt für den gesamten Lauf offen. Eine Member-Sitzung bleibt von der ersten
    Anmeldung bis zum Ende oder Fehlschlag dieses Members offen.

.PARAMETER GoverningTenantFqdn
    Pflicht. FQDN (oder Tenant-GUID) des Masters.

.PARAMETER GovernedTenantFqdn
    Ein oder mehrere Member-Tenants (FQDN oder Tenant-GUID). Pflicht, wenn -ConfigurationPath fehlt. Zusammen mit
    -ConfigurationPath wählt der Parameter Member aus der Konfiguration aus. Höchstens 20 Member je Lauf.

.PARAMETER ConfigurationPath
    Optional. Pfad der governanceRelationships.json des Masters. Alle tenantPrimaryDomain-Einträge der Gruppen
    tenantGroup* (ohne Doppelte) sind dann die Member. governanceTenantPrimaryDomain muss zu -GoverningTenantFqdn
    passen. Eine Zuordnung der Gruppen zu Template-Präfixen erfolgt in Phase 1 nicht.

.PARAMETER EngineModulePath
    Optional. Ordner des gebauten Moduls oder Pfad der AzureApiEngine.psd1 (Standard: Ordner AzureApiEngine neben
    dem Skript). Das gebaute Modul stellt Lennart bereit. Der Ordner muss AzureApiEngine.dll,
    Microsoft.Identity.Client.dll und Microsoft.IdentityModel.Abstractions.dll enthalten. Das Skript baut oder lädt
    nichts herunter. Heruntergeladene Dateien vorher mit Unblock-File freigeben.

.PARAMETER RoleActivationDurationMinutes
    Optional (Standard 60, Bereich 30 bis 1440). Aktivierungsdauer in Minuten, wenn das Skript eine Rolle über PIM
    aktiviert. Das Minimum von 30 Minuten ergibt sich aus der Prüfung der Restlaufzeit: Je Tenant müssen
    mindestens 15 Minuten bleiben, nachdem Anmeldung und Rolle bereitstehen. Die Dauer muss durch die
    ExpirationRule der PIM-Richtlinie des Tenants erlaubt sein.

.PARAMETER RoleActivationJustification
    Optional. Begründungstext für die PIM-Aktivierung (Pflichtfeld bei aktivierter Justification-Regel).

.PARAMETER RoleActivationTicketNumber
    Optional. Ticketnummer für die PIM-Aktivierung, falls die PIM-Richtlinie Ticketing verlangt.

.PARAMETER RoleActivationTicketSystem
    Optional. Ticketsystem für die PIM-Aktivierung, falls die PIM-Richtlinie Ticketing verlangt.

.PARAMETER TimeoutMinutes
    Optional (Standard 10). Wartezeit je Wartevorgang in Minuten, etwa auf die Sichtbarkeit der Einladung im
    Master.

.PARAMETER LogPath
    Optional. Pfad einer Logdatei (UTF-8, Zeitstempel in UTC, wird fortgeschrieben); das Verzeichnis muss
    existieren. Ohne Angabe erfolgt nur die Konsolenausgabe. Die Datei enthält niemals Tokens.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'master001.onmicrosoft.com'
        GovernedTenantFqdn  = 'member001.onmicrosoft.com'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Ein Member: Anmeldung am Master und Rolle, danach Member-Anmeldung, Einladung und Bestätigung im Master.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
        ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf

    Alle Member der Konfiguration. Mit -WhatIf erfolgen nur Anmeldungen und lesende Aufrufe. Eine nur berechtigte
    Rolle wird nicht aktiviert und keine Einladung gesendet; der Member ist dann Planned. Eine vorhandene gültige
    Einladung wird im Master bestätigt (Invited), ein Member im Modus reconciliation bleibt Ready. Ist die
    Master-Rolle nur berechtigt, sind Modus und Einladungseinstellung nicht lesbar: Alle Member sind Planned, und
    kein Member wird angemeldet.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn           = 'master001.onmicrosoft.com'
        GovernedTenantFqdn            = 'member001.onmicrosoft.com', 'member002.onmicrosoft.com'
        EngineModulePath              = 'C:\Tools\AzureApiEngine'
        RoleActivationDurationMinutes = 120
        RoleActivationJustification   = 'Governance-Handshake CID-2606'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Zwei Member, ein Modulordner an anderer Stelle und angepasste PIM-Aktivierung.

.INPUTS
    Keine Pipeline-Eingabe.

.OUTPUTS
    Je Member ein Objekt mit Member, Status (Invited, Ready, Failed, Planned), Mode, InvitationId, InvitationReused,
    RoleUsed, RoleActivated, Duration, DurationSeconds und Message. Die Standardansicht zeigt Member, Status,
    InvitationId und Duration; alle Eigenschaften stehen im Objekt. Der Exitcode ist 1, wenn mindestens ein
    Member Failed ist. Fehler vor dem ersten Member (Master) beenden das Skript mit einer Ausnahme.

.NOTES
    Voraussetzungen:
      - PowerShell 7.6 oder neuer, gestartet mit pwsh.exe (die AzureApiEngine ist für .NET 10 gebaut). Die Zeile
        #Requires -Version 7.6 stoppt jede andere Version. Windows PowerShell 5.1 (powershell.exe) wird nicht
        unterstützt.
      - Der gebaute Modulordner der AzureApiEngine (siehe -EngineModulePath); Lennart stellt ihn bereit. Er wird
        nicht mitgeliefert, gebaut oder heruntergeladen.
      - Die TenantGovernance- und PIM-Berechtigungen sind je Tenant vorab von Atruvia mit Administratoreinwilligung
        bereitgestellt. Das Skript fordert keine Einwilligung an und erteilt keine. Fehlt ein Scope im Token,
        stoppt es mit einer Meldung, die Tenant, Konto und Scope nennt.
      - Die Rolle 'Tenant Governance Administrator' oder 'Global Administrator' im Master und im jeweiligen Member,
        aktiv oder in PIM berechtigt (direkt oder über eine rollenzuweisbare Gruppe).
      - Im Master müssen Einladungen aktiviert sein (canReceiveInvitations = true, Standard: aus). Das Skript liest
        die Einstellung nur.

    Berechtigungen (delegiert, Standard-Scope https://graph.microsoft.com/.default; keine App-Registrierung, kein
    Secret):
      Master  TenantGovernance-Setting.Read.All, TenantGovernance-Invitation.Read.All,
              TenantGovernance-Relationship.Read.All, TenantGovernance-Request.ReadWrite.All,
              TenantGovernance-PolicyTemplate.Read.All, RoleEligibilitySchedule.Read.Directory,
              RoleAssignmentSchedule.ReadWrite.Directory, User.Read
      Member  TenantGovernance-Invitation.ReadWrite.All, TenantGovernance-Request.ReadWrite.All,
              RoleEligibilitySchedule.Read.Directory, RoleAssignmentSchedule.ReadWrite.Directory, User.Read
              (TenantGovernance-Request.ReadWrite.All ist für die Annahme in Phase 2 vorgesehen.)

    Anmeldungen je Tenant (interaktiv, Browser):
      - Rolle vor der ersten Anmeldung bereits aktiv: 1 Anmeldung je Tenant.
      - Rolle durch das Skript aktiviert: 2 Anmeldungen je Tenant. Nach einer Aktivierung enthält das gehaltene
        Token die Rolle nicht im Claim wids; die zweite Anmeldung mit demselben Konto liefert ein Token mit der
        Rolle. Dasselbe gilt, wenn eine aktive Rolle im gehaltenen Token fehlt. Maßgeblich ist allein der Claim
        wids, nie der Zeitpunkt der Ausstellung. Ein anderes Konto, ein anderer Tenant oder eine auch danach
        fehlende Rolle stoppt den Tenant (Failed).
      Beispiel: Ein Master und ein Member, in beiden nur berechtigt: 4 Anmeldungen.

    Token und Rollenlaufzeit: Tokens werden nicht erneuert. Vor jedem Member wird die Restlaufzeit des
    Master-Tokens geprüft, nach der Anmeldung eines Members die des Member-Tokens (jeweils Claim exp) zusammen mit
    dem Ende der aktiven Rolle; bei mehreren aktiven Zuweisungen derselben Rolle zählt das späteste Ende (eine
    Zuweisung ohne Ende begrenzt nicht). Bleiben weniger als 15 Minuten, wird dieser Member abgebrochen; ist es das
    Master-Token, trifft das alle noch offenen Member, und sie sind in einem neuen Lauf zu bearbeiten.

    API-Versionen:
      Alle Aufrufe nutzen ausschließlich Microsoft Graph v1.0 (einschließlich der PIM-Endpunkte
      roleAssignmentScheduleInstances/filterByCurrentUser, roleEligibilityScheduleInstances/filterByCurrentUser
      und roleAssignmentScheduleRequests). Es werden keine Beta-Endpunkte verwendet.

    Grenzen:
      - Phase 2 (Request, Annahme, Abgleich, Terminierung) ist nicht umgesetzt. Die Abgleichsfunktionen
        (Get-ReconciliationPlan und Hilfsfunktionen) sind vorhanden, aber nicht eingebunden. Verwaiste
        Beziehungen werden nur gemeldet, nie terminiert.
      - Die PIM-Aktivierung unterstützt direkte und gruppenbasierte Entra-Rollenberechtigungen
        (unifiedRoleAssignmentScheduleRequest, selfActivate). Verlangt die PIM-Richtlinie eine Genehmigung
        (PendingApproval) oder einen zusätzlichen Authentifizierungskontext, bricht das Skript mit einem Hinweis
        ab. Eine automatische Deaktivierung beim Beenden erfolgt nicht.
      - Wiederholt werden nur HTTP 429, "Group <id> does not exist", HTTP 404 beim Lesen von Einladungen und
        Requests (Propagation) und einmalig HTTP 403 nach einer Rollenaktivierung (Backoff 4, 8, 16, danach
        30 Sekunden, höchstens 7 Versuche). HTTP 502, 503 und 504 werden nicht wiederholt; Retry-After wird nicht
        ausgewertet. Öffnet die Engine ihren Schutzschalter (Circuit Breaker), schlägt der Member fehl.
      - Höchstens 20 Member je Lauf. Eine unbeaufsichtigte Ausführung gibt es nicht.

    Sicherheit:
      - Tokens werden nie gespeichert, protokolliert oder in Fehlertexte übernommen.
      - Außer Microsoft Graph wird nur der öffentliche Metadatenendpunkt von login.microsoftonline.com abgefragt
        (FQDN zu Tenant-ID, ohne Anmeldedaten).
      - Die Logdatei enthält Tenant-FQDNs, Tenant-IDs, Einladungs-IDs, angemeldete Konten und ggf. PIM-Ticketangaben,
        aber niemals Tokenwerte oder Bearer-Header.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GoverningTenantFqdn,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]] $GovernedTenantFqdn,

    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ConfigurationPath,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(30, 1440)]
    [int] $RoleActivationDurationMinutes = 60,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)',

    [Parameter()]
    [string] $RoleActivationTicketNumber = '',

    [Parameter()]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ausschließlich Microsoft Graph v1.0 (auch für die PIM-Prüfung und -Aktivierung).
$script:GraphV1 = 'https://graph.microsoft.com/v1.0'
$script:InvitationsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceInvitations"
$script:RelationshipsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceRelationships"
$script:SettingsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/settings"
$script:MeEndpoint = "$($script:GraphV1)/me"
$script:RoleAssignmentInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleEligibilityInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleAssignmentRequestsEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleRequests"

# Anmeldung: Standard-Scope und öffentlicher Client, für den die Einwilligung in den Tenants vorab besteht.
$script:GraphDefaultScope = 'https://graph.microsoft.com/.default'
$script:GraphCliClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
# Zweite Anmeldung: Eine andere Redirect-URI-Zeichenfolge wählt einen neuen MSAL-Client mit leerem Cache.
$script:LoopbackRedirectUri = 'http://localhost'

$script:PimRequiredScopes = @(
    'RoleEligibilitySchedule.Read.Directory'
    'RoleAssignmentSchedule.ReadWrite.Directory'
    'User.Read'
)
$script:MasterRequiredScopes = @(
    'TenantGovernance-Setting.Read.All'
    'TenantGovernance-Invitation.Read.All'
    'TenantGovernance-Relationship.Read.All'
    'TenantGovernance-Request.ReadWrite.All'
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:MemberRequiredScopes = @(
    'TenantGovernance-Invitation.ReadWrite.All'
    'TenantGovernance-Request.ReadWrite.All'
) + $script:PimRequiredScopes

$script:PrimaryGovernanceRoleName = 'Tenant Governance Administrator'
$script:FallbackGovernanceRoleName = 'Global Administrator'
# Feste Reihenfolge der Rollen. Die Rollen-IDs werden zur Laufzeit über den Anzeigenamen ermittelt (keine festen IDs).
$script:GovernanceRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
$script:DefaultActivationDurationMinutes = 60
$script:DefaultActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)'
# Tokens werden nicht erneuert: Je Tenant müssen mindestens so viele Minuten Token- und Rollenlaufzeit bleiben.
$script:MinimumRemainingMinutes = 15

# Engine und Lauf.
$script:EngineRequiredFiles = @(
    'AzureApiEngine.psd1'
    'AzureApiEngine.dll'
    'Microsoft.Identity.Client.dll'
    'Microsoft.IdentityModel.Abstractions.dll'
)
$script:EngineRequiredCommands = @(
    'New-AzureApiEngine'
    'Start-AzureApiEngine'
    'Stop-AzureApiEngine'
    'Remove-AzureApiEngine'
    'Connect-AzureApiEngine'
    'Invoke-AzureApiRequest'
    'Resolve-AzureTenantId'
)
$script:MaximumMembersPerRun = 20

# Graph-Transport: sieben Versuche, Wartezeit 4, 8, 16, danach 30 Sekunden.
$script:GraphMaximumAttempts = 7
$script:GraphMaximumDelaySeconds = 30
$script:GraphRequestTimeoutSeconds = 60

$script:GuidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
$script:LogFilePath = $null

# Aktive Governance-Sitzung; nur Use-GovernanceSession setzt und stellt sie wieder her.
$script:ActiveSession = $null

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

function Protect-SensitiveText {
    <#
    .SYNOPSIS
        Entfernt Bearer- und JWT-Werte aus Meldungen.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    $text = [string] $Value
    $text = [regex]::Replace($text, '(?i)\bBearer\s+[A-Za-z0-9._~+/=\-]+', 'Bearer <redacted>')
    $text = [regex]::Replace($text, '\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+', '<redacted-jwt>')

    return $text
}

function Initialize-LogFile {
    <#
    .SYNOPSIS
        Übernimmt -LogPath als Logdatei (Verzeichnis muss existieren); ohne Angabe nur Konsolenausgabe.
    #>
    param(
        [string] $RequestedPath
    )

    if ([string]::IsNullOrWhiteSpace($RequestedPath)) {
        return
    }

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $RequestedPath
    )

    $directory = [System.IO.Path]::GetDirectoryName($fullPath)

    if (-not [System.IO.Directory]::Exists($directory)) {
        throw "Das Verzeichnis für die Logdatei existiert nicht: $directory"
    }

    $script:LogFilePath = $fullPath
}

function Write-Log {
    <#
    .SYNOPSIS
        Schreibt eine Meldung auf die Konsole und, falls -LogPath gesetzt ist, mit UTC-Zeitstempel in die Logdatei.
    .DESCRIPTION
        Die einzige Logfunktion des Skripts. ERROR wird rot ausgegeben, ohne selbst einen Fehler auszulösen. Bearer-
        und JWT-Werte werden vor jeder Ausgabe entfernt; Tokens gelangen weder auf die Konsole noch in die Logdatei.
        Die Logdatei wird in UTF-8 fortgeschrieben, auch unter -WhatIf. Ein Schreibfehler wird gemeldet und bricht
        den Ablauf nicht ab.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO'
    )

    $safeMessage = Protect-SensitiveText -Value $Message
    $timestamp = [DateTime]::UtcNow.ToString('o')
    $line = "[$timestamp] [$Level] $safeMessage"

    if ($Level -eq 'ERROR') {
        Write-Host $safeMessage -ForegroundColor Red
    }
    elseif ($Level -eq 'WARN') {
        Write-Warning $safeMessage
    }
    else {
        Write-Host $safeMessage
    }

    if (-not $script:LogFilePath) {
        return
    }

    try {
        Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8 -WhatIf:$false
    }
    catch {
        Write-Warning "Die Logdatei konnte nicht geschrieben werden: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

function Get-SafeProperty {
    <#
    .SYNOPSIS
        Liefert den Wert einer Eigenschaft (Objekt oder Dictionary); fehlt sie, den Standardwert.
    .DESCRIPTION
        Unter StrictMode löst der direkte Zugriff auf eine fehlende Eigenschaft einen Fehler aus; Graph-Antworten
        enthalten nicht in jedem Fall alle Felder.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }

        return $Default
    }

    $property = $InputObject.PSObject.Properties[$Name]

    if ($null -eq $property) {
        return $Default
    }

    return $property.Value
}

function Get-SafeArray {
    <#
    .SYNOPSIS
        Liefert die Elemente einer Listen-Eigenschaft ohne $null-Einträge; fehlt sie, nichts.
    .DESCRIPTION
        Aufruf immer mit @(...), damit auch null oder ein Element ein Array ergibt.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $value = Get-SafeProperty -InputObject $InputObject -Name $Name

    if ($null -eq $value) {
        return
    }

    foreach ($item in @($value)) {
        if ($null -ne $item) {
            $item
        }
    }
}

function ConvertTo-UtcDateTime {
    <#
    .SYNOPSIS
        Wandelt einen Graph-Zeitstempel (Text, DateTime oder DateTimeOffset) in UTC um; bei Fehlern $null.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    if ($Value -is [DateTimeOffset]) {
        return $Value.UtcDateTime
    }

    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        }

        return $Value.ToUniversalTime()
    }

    $text = ([string] $Value).Trim()

    if ($text.Length -eq 0) {
        return $null
    }

    $parsed = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    $culture = [System.Globalization.CultureInfo]::InvariantCulture

    if ([DateTimeOffset]::TryParse($text, $culture, $styles, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }

    return $null
}

function Test-TenantIdentifier {
    <#
    .SYNOPSIS
        Prüft, ob ein Wert eine Tenant-GUID oder ein FQDN ist (Schutz vor Zeichen, die in URLs und Filtern stören).
    #>
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }

    $fqdnPattern = '^(?=.{4,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'

    return ($Value -match $script:GuidPattern) -or ($Value -match $fqdnPattern)
}

function ConvertFrom-UnixTimeSeconds {
    <#
    .SYNOPSIS
        Wandelt einen Unix-Zeitstempel in Sekunden (JWT-Claims iat und exp) in UTC um; bei ungültigen Werten $null.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
        return $null
    }

    try {
        return [DateTimeOffset]::FromUnixTimeSeconds([long] $Value).UtcDateTime
    }
    catch {
        return $null
    }
}

function Format-UtcAndLocalTime {
    <#
    .SYNOPSIS
        Formatiert eine UTC-Zeit für Meldungen an den Operator zusammen mit der Ortszeit.
    .DESCRIPTION
        Graph und Token liefern UTC. Ohne Ortszeit werden Gültigkeitsangaben leicht um die Zeitzonendifferenz
        falsch gelesen.
    #>
    param(
        [AllowNull()]
        [object] $Utc
    )

    if ($null -eq $Utc) {
        return 'unbekannt'
    }

    $utcTime = ([DateTime] $Utc).ToUniversalTime()

    return '{0:yyyy-MM-dd HH:mm} UTC ({1:HH:mm} Ortszeit)' -f $utcTime, $utcTime.ToLocalTime()
}

# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------

function Get-EngineMissingMessage {
    <#
    .SYNOPSIS
        Baut die Meldung für ein fehlendes Engine-Modul einschließlich des Hinweises, wo es zu beschaffen ist.
    .DESCRIPTION
        Das Skript baut oder lädt nichts herunter. Das gebaute Modul stellt Lennart bereit. Die Meldung nennt die
        erforderlichen Dateien und den Standardordner neben dem Skript.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Problem
    )

    $defaultFolder = Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'

    return (
        "$Problem Das Skript baut oder lädt nichts herunter. Das gebaute Modul der AzureApiEngine stellt Lennart " +
        'bereit. Der Modulordner muss AzureApiEngine.psd1, AzureApiEngine.dll, Microsoft.Identity.Client.dll und ' +
        'Microsoft.IdentityModel.Abstractions.dll enthalten. ' +
        "Den Ordner nach '$defaultFolder' legen (Standard, neben dem Skript) oder mit -EngineModulePath angeben. " +
        'Heruntergeladene Dateien vorher mit Unblock-File freigeben.'
    )
}

function Import-GovernanceEngine {
    <#
    .SYNOPSIS
        Prüft den gebauten Modulordner der AzureApiEngine und lädt das Modul.
    .DESCRIPTION
        Akzeptiert den Modulordner oder den Pfad der AzureApiEngine.psd1. Fehlt eine der Dateien
        AzureApiEngine.psd1, AzureApiEngine.dll, Microsoft.Identity.Client.dll oder
        Microsoft.IdentityModel.Abstractions.dll, stoppt die Funktion mit einer Meldung, die die fehlende Datei nennt
        und sagt, wo das Modul zu beschaffen ist. Es wird nichts gebaut oder heruntergeladen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

    if (-not (Test-Path -LiteralPath $fullPath)) {
        throw (Get-EngineMissingMessage -Problem "Der Pfad '$fullPath' des Engine-Moduls existiert nicht.")
    }

    $moduleDirectory = if (Test-Path -LiteralPath $fullPath -PathType Container) {
        $fullPath
    }
    else {
        Split-Path -Path $fullPath -Parent
    }

    foreach ($fileName in $script:EngineRequiredFiles) {
        $filePath = Join-Path -Path $moduleDirectory -ChildPath $fileName

        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
            $problem = "Die Datei '$fileName' fehlt im Modulordner '$moduleDirectory'."
            throw (Get-EngineMissingMessage -Problem $problem)
        }
    }

    $manifestPath = Join-Path -Path $moduleDirectory -ChildPath 'AzureApiEngine.psd1'

    try {
        Import-Module -Name $manifestPath -Force -ErrorAction Stop
    }
    catch {
        $detail = Protect-SensitiveText -Value $_.Exception.Message
        throw (
            "Das Engine-Modul konnte aus '$manifestPath' nicht geladen werden: $detail " +
            'Bei heruntergeladenen Dateien zuerst Unblock-File auf den Modulordner anwenden. Die Engine setzt ' +
            'PowerShell 7.6 oder neuer voraus (net10.0).'
        )
    }

    foreach ($commandName in $script:EngineRequiredCommands) {
        if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            throw "Das Engine-Modul '$manifestPath' stellt das Cmdlet '$commandName' nicht bereit."
        }
    }
}

function New-GovernanceEngine {
    <#
    .SYNOPSIS
        Erstellt und startet die AzureApiEngine mit genau einem Versuch je Anfrage.
    .DESCRIPTION
        Die eingebauten Profile der Engine wiederholen HTTP 429, 502, 503 und 504 bis zu fünfmal. Das würde sich mit
        den gezielten Wiederholungen in Invoke-Graph vervielfachen. Die Retry-Richtlinie hat deshalb einen Versuch
        und keine Regeln; alle Wiederholungen liegen in Invoke-Graph. Weitere Einstellungen: kein Batching, keine
        Vereinfachung der value-Eigenschaft und kein automatisches Paging, damit Antworten die Form der Graph-Seite
        behalten (value und @odata.nextLink), sowie die vollständige Fehlerzusammenfassung.
    #>
    $retryPolicy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
    $retryPolicy.DefaultMaxAttempts = 1
    $retryPolicy.Rules.Clear()

    $engineParameters = @{
        RetryPolicyConfig = $retryPolicy
        DisableBatch      = $true
        ValueFlattening   = 'NoFlatten'
        PagingMode        = 'Manual'
        FullErrorSummary  = $true
        Concurrency       = 2
    }
    $engine = New-AzureApiEngine @engineParameters

    try {
        Start-AzureApiEngine -Engine $engine
    }
    catch {
        Stop-GovernanceEngine -Engine $engine
        throw
    }

    return $engine
}

function Stop-GovernanceEngine {
    <#
    .SYNOPSIS
        Stoppt die Engine und gibt sie frei; Fehler werden gemeldet und überdecken keine Ausnahme im finally-Block.
    #>
    param(
        [AllowNull()]
        [object] $Engine
    )

    if ($null -eq $Engine) {
        return
    }

    try {
        Stop-AzureApiEngine -Engine $Engine -TimeoutSeconds 30
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht sauber stoppen: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }

    try {
        Remove-AzureApiEngine -Engine $Engine
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht freigeben: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }
}

function Resolve-GovernanceTenantId {
    <#
    .SYNOPSIS
        Löst FQDN oder GUID eines Tenants über Resolve-AzureTenantId in die Tenant-ID auf; sonst $null.
    .DESCRIPTION
        Kein Graph-Aufruf: Die Engine fragt den öffentlichen Metadatenendpunkt von login.microsoftonline.com ohne
        Anmeldung ab. Das Ergebnis ist die GUID im Format D in Kleinbuchstaben; nur so trifft die spätere Anmeldung
        denselben MSAL-Client wie die Abfrage der Token-Claims.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Tenant
    )

    if (-not (Test-TenantIdentifier -Value $Tenant)) {
        return $null
    }

    try {
        $resolved = [string] (Resolve-AzureTenantId -Tenant $Tenant.Trim() -TimeoutSeconds 20)
    }
    catch {
        Write-Verbose "Die Tenant-ID zu '$Tenant' konnte nicht aufgelöst werden: $($_.Exception.Message)"
        return $null
    }

    if ($resolved -notmatch $script:GuidPattern) {
        return $null
    }

    return ([guid] $resolved).ToString('D')
}

# ---------------------------------------------------------------------------
# Token und Anmeldung
# ---------------------------------------------------------------------------

function ConvertFrom-AccessToken {
    <#
    .SYNOPSIS
        Dekodiert die Claims eines Zugriffstokens im Speicher.
    .DESCRIPTION
        Liest nur das Payload-Segment und liefert die benötigten, nicht geheimen Claims. Der Tokenwert wird weder
        ausgegeben noch gespeichert und kommt in keiner Fehlermeldung vor. Ein Token gilt als delegiert, wenn es
        Scopes (scp) trägt und nicht als Anwendungstoken (idtyp = app) ausgestellt wurde.
    .OUTPUTS
        PSCustomObject mit TenantId, Account, Scopes, Wids, IdType, IsDelegated, IssuedAt und Expires (UTC).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    $segments = $AccessToken.Split('.')

    if ($segments.Count -lt 2) {
        throw 'Das Zugriffstoken enthält kein lesbares Payload-Segment.'
    }

    try {
        $payloadText = $segments[1].Replace('-', '+').Replace('_', '/')
        $payloadText = $payloadText.PadRight($payloadText.Length + (4 - $payloadText.Length % 4) % 4, '=')
        $payload = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payloadText)) |
            ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw 'Das Zugriffstoken enthält kein lesbares Payload-Segment.'
    }

    $account = ''

    foreach ($claimName in @('upn', 'unique_name', 'preferred_username', 'email')) {
        $candidate = [string] (Get-SafeProperty -InputObject $payload -Name $claimName)

        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            $account = $candidate
            break
        }
    }

    $scopes = @(([string] (Get-SafeProperty -InputObject $payload -Name 'scp')) -split ' ' | Where-Object { $_ })
    $idType = [string] (Get-SafeProperty -InputObject $payload -Name 'idtyp')

    return [pscustomobject]@{
        TenantId    = [string] (Get-SafeProperty -InputObject $payload -Name 'tid')
        Account     = $account
        Scopes      = [string[]] $scopes
        Wids        = [string[]] @(Get-SafeArray -InputObject $payload -Name 'wids')
        IdType      = $idType
        IsDelegated = ($scopes.Count -gt 0) -and ($idType -ne 'app')
        IssuedAt    = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'iat')
        Expires     = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'exp')
    }
}

function Request-EngineToken {
    <#
    .SYNOPSIS
        Fragt den MSAL-Client der Engine nach einem Token für einen Tenant; ohne Token $null.
    .DESCRIPTION
        Ohne -NewClient antwortet derselbe MSAL-Client, den Connect-AzureApiEngine angelegt hat (gleicher Tenant,
        gleicher Client, gleiche Redirect-URI), aus seinem Cache ohne Eingabeaufforderung. Dafür muss die
        Redirect-URI ein echtes null sein (NullString): PowerShell macht aus $null für einen .NET-String-Parameter
        sonst eine leere Zeichenfolge, und die Engine bildet den Client-Schlüssel aus der Redirect-URI.
        Mit -NewClient wählt eine andere Redirect-URI-Zeichenfolge einen neuen MSAL-Client mit leerem Cache. Der
        Operator meldet sich dann erneut interaktiv an, und MSAL kann kein vor der Rollenaktivierung ausgestelltes
        Token zurückgeben. Das Token wird hier nicht in die Engine übernommen; das geschieht erst nach der Prüfung
        (Update-GovernanceSessionToken).
    .OUTPUTS
        PSCustomObject mit Entry (das Token der Engine, nur im Speicher) und Claims, oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [switch] $NewClient
    )

    $normalizedTenantId = ([guid] $TenantId).ToString('D')
    $redirectUri = if ($NewClient) {
        $script:LoopbackRedirectUri
    }
    else {
        [System.Management.Automation.Language.NullString]::Value
    }
    $scopes = [string[]] @($script:GraphDefaultScope)

    $entry = $Engine.Msal.AcquireInteractiveAsync(
        $normalizedTenantId,
        $scopes,
        $script:GraphCliClientId,
        $redirectUri,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()

    if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string] $entry.Token)) {
        return $null
    }

    return [pscustomobject]@{
        Entry  = $entry
        Claims = ConvertFrom-AccessToken -AccessToken ([string] $entry.Token)
    }
}

function Get-EngineTokenClaims {
    <#
    .SYNOPSIS
        Liest die Claims des Tokens, das die Engine für einen Tenant hält; ohne Token $null.
    .DESCRIPTION
        Connect-AzureApiEngine liefert das Token nicht zurück. Die Funktion fragt über Request-EngineToken denselben
        MSAL-Client nach dem Token; er antwortet aus seinem Cache ohne Eingabeaufforderung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId
    )

    $result = Request-EngineToken -Engine $Engine -TenantId $TenantId

    if ($null -eq $result) {
        return $null
    }

    return $result.Claims
}

function Assert-TokenIdentity {
    <#
    .SYNOPSIS
        Prüft nach jeder Anmeldung Tenant, Anmeldeart, Konto und Scopes und bricht bei Abweichung ab.
    .DESCRIPTION
        Vor dem ersten Graph-Aufruf müssen alle Bedingungen gelten: Die Tenant-ID des Tokens entspricht der
        aufgelösten Tenant-ID, das Token ist ein delegiertes Token, und alle erforderlichen Scopes stehen im Token.
        Mit -ForbiddenTenantId wird der Master für einen Member ausgeschlossen. Mit -ExpectedAccount muss die
        erneute Anmeldung dasselbe Konto liefern. Fehlt ein Scope, nennt die Meldung Tenant, Konto und Scope; das
        Skript fordert keine Einwilligung an und erteilt keine.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [string] $ForbiddenTenantId = '',

        [string] $ExpectedAccount = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $tokenTenantId = [string] $Claims.TenantId
    $account = [string] $Claims.Account
    $shownTenantId = if ([string]::IsNullOrWhiteSpace($tokenTenantId)) { '(unbekannt)' } else { $tokenTenantId }

    if (-not [string]::IsNullOrWhiteSpace($ForbiddenTenantId) -and
        [string]::Equals($tokenTenantId, $ForbiddenTenantId, $comparison)) {
        throw (
            "Die Anmeldung erfolgte im Master-Tenant $tokenTenantId; erwartet wird der Member-Tenant $TenantFqdn " +
            "($ExpectedTenantId). Bitte erneut anmelden und ein Konto des Member-Tenants wählen."
        )
    }

    if (-not [string]::Equals($tokenTenantId, $ExpectedTenantId, $comparison)) {
        throw (
            "Die Anmeldung erfolgte im Tenant $shownTenantId; erwartet wird $TenantFqdn ($ExpectedTenantId). " +
            'Bitte erneut anmelden und ein Konto dieses Tenants wählen.'
        )
    }

    if (-not [bool] $Claims.IsDelegated) {
        throw (
            "Das Token für den Tenant '$TenantFqdn' ist kein delegiertes Token (Anmeldung im Namen eines " +
            'Benutzers); erwartet wird eine interaktive Benutzeranmeldung.'
        )
    }

    if ([string]::IsNullOrWhiteSpace($account)) {
        throw (
            "Das Token im Tenant '$TenantFqdn' ($ExpectedTenantId) enthält keine Kontokennung. " +
            'Bitte die Anmeldung mit dem vorgesehenen Konto wiederholen.'
        )
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedAccount) -and
        -not [string]::Equals($account, $ExpectedAccount, $comparison)) {
        throw (
            "Die erneute Anmeldung im Tenant '$TenantFqdn' ($ExpectedTenantId) erfolgte als '$account'; erwartet " +
            "wird dasselbe Konto '$ExpectedAccount' wie bei der ersten Anmeldung. Der Tenant wird nicht " +
            'weiterverarbeitet.'
        )
    }

    $missingScopes = @($RequiredScopes | Where-Object { $Claims.Scopes -notcontains $_ })

    if ($missingScopes.Count -gt 0) {
        throw (
            "Voraussetzung nicht erfüllt: Im Tenant '$TenantFqdn' ($ExpectedTenantId) fehlen dem Token des Kontos " +
            "'$account' die vorab bereitgestellten Berechtigungen: $($missingScopes -join ', '). Die " +
            'Einwilligung wird vorab durch Atruvia bereitgestellt; das Skript fordert sie nicht an und erteilt ' +
            'sie nicht.'
        )
    }
}

function Connect-GovernanceTenant {
    <#
    .SYNOPSIS
        Meldet interaktiv an einem Tenant an (AzureApiEngine) und prüft das Token, bevor ein Graph-Aufruf folgt.
    .DESCRIPTION
        Die Anmeldung läuft im Browser über Connect-AzureApiEngine. Das Konto wählt der Operator; es werden keine
        Kontovorgaben übergeben. Danach werden die Claims im Speicher gelesen, "Signed in as <Konto> in
        <Tenant>" ausgegeben und Tenant, Anmeldeart und Scopes mit Assert-TokenIdentity geprüft. Kommt kein Token
        zurück, steht "Sign-in did not complete for <Tenant>" im Log, und die Funktion bricht mit einer Meldung ab;
        der aufrufende Ablauf markiert den Tenant als Failed.
    .PARAMETER Session
        Sitzung aus New-GovernanceSession. Account und Claims werden nach erfolgreicher Prüfung gesetzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $claims = $null
    $failure = $null
    $Session.SignInCount++

    Write-Log -Message (
        "Anmeldung am $($Session.Kind) $($Session.TenantFqdn): Bitte im Browser das Konto wählen und die " +
        'Anmeldung vollständig abschließen.'
    )

    try {
        $connectParameters = @{
            Engine   = $Session.Engine
            TenantId = $Session.TenantId
            ClientId = $script:GraphCliClientId
        }
        $connection = Connect-AzureApiEngine @connectParameters

        if ($null -ne $connection) {
            $claims = Get-EngineTokenClaims -Engine $Session.Engine -TenantId $Session.TenantId
        }
    }
    catch {
        $failure = $_
    }

    if ($null -eq $claims) {
        Write-Log -Level WARN -Message "Sign-in did not complete for $($Session.TenantFqdn)"
        $detail = if ($null -ne $failure) {
            "Ursprünglicher Fehler: $(Protect-SensitiveText -Value $failure.Exception.Message)"
        }
        else {
            'Die Engine hat kein Token zurückgegeben.'
        }

        throw (
            "Die Anmeldung am Tenant '$($Session.TenantFqdn)' ($($Session.TenantId)) wurde nicht abgeschlossen; " +
            'es wurde kein Token ausgestellt. Das Anmeldefenster kann hinter anderen Fenstern liegen oder die ' +
            "Anmeldung wurde abgebrochen; danach MFA und Conditional Access prüfen. $detail"
        )
    }

    $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
    $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
    Write-Log -Message "Signed in as $accountText in $tenantText"

    $identityParameters = @{
        Claims            = $claims
        ExpectedTenantId  = $Session.TenantId
        TenantFqdn        = $Session.TenantFqdn
        RequiredScopes    = $Session.RequiredScopes
        ForbiddenTenantId = $Session.ForbiddenTenantId
    }
    Assert-TokenIdentity @identityParameters

    $Session.Account = $claims.Account
    $Session.Claims = $claims
}

# ---------------------------------------------------------------------------
# Sitzung
# ---------------------------------------------------------------------------

function New-GovernanceSession {
    <#
    .SYNOPSIS
        Erzeugt das Sitzungsobjekt eines Tenants (Master oder Member) für die Engine.
    .DESCRIPTION
        Die Sitzung hält Engine, Tenant, erforderliche Scopes sowie Konto und Claims des aktuellen Tokens. Die Tokens
        selbst liegen nur in der Engine im Arbeitsspeicher. ForbiddenRetryRemaining zählt die Wiederholungen bei
        HTTP 403, die Invoke-Graph nach einer Rollenaktivierung dieser Sitzung noch ausführen darf (zunächst 0).
        RoleName, RoleDefinitionId, RoleActivated, RoleEndUtc, RoleReady und RoleSkippedByWhatIf halten das Ergebnis
        der Rollenvorbereitung (Initialize-GovernanceRole).
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [string] $ForbiddenTenantId = ''
    )

    return [pscustomobject]@{
        Kind                    = $Kind
        Engine                  = $Engine
        TenantFqdn              = $TenantFqdn
        TenantId                = ([guid] $TenantId).ToString('D')
        ForbiddenTenantId       = $ForbiddenTenantId
        RequiredScopes          = $RequiredScopes
        Account                 = ''
        Claims                  = $null
        SignInCount             = 0
        ForbiddenRetryRemaining = 0
        RoleName                = ''
        RoleDefinitionId        = ''
        RoleActivated           = $false
        RoleEndUtc              = $null
        RoleReady               = $false
        RoleSkippedByWhatIf     = $false
    }
}

function Use-GovernanceSession {
    <#
    .SYNOPSIS
        Führt einen Skriptblock im Kontext einer Governance-Sitzung aus; alle Graph-Aufrufe gehen an deren Tenant.
    .DESCRIPTION
        Invoke-Graph liest Tenant und Engine aus der aktiven Sitzung. Nur diese Funktion setzt die Sitzung; im
        finally-Block wird die vorherige wiederhergestellt, auch nach einem Fehler. Ohne aktive Sitzung stoppt
        Invoke-Graph mit einem Fehler, damit kein Aufruf im falschen Tenant landet. Rückgabewerte des Skriptblocks
        gelangen unverändert an den Aufrufer.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [scriptblock] $ScriptBlock
    )

    foreach ($propertyName in @('Engine', 'TenantId', 'TenantFqdn')) {
        if ($null -eq $Session.PSObject.Properties[$propertyName]) {
            throw "Ungültige Governance-Sitzung: Die Eigenschaft '$propertyName' fehlt."
        }
    }

    $previousSession = $script:ActiveSession
    $script:ActiveSession = $Session

    try {
        & $ScriptBlock
    }
    finally {
        $script:ActiveSession = $previousSession
    }
}

function Assert-ActiveSession {
    <#
    .SYNOPSIS
        Stellt sicher, dass genau die übergebene Sitzung aktiv ist, bevor Graph-Aufrufe für ihren Tenant folgen.
    .DESCRIPTION
        Funktionen, die eine Sitzung als Parameter erhalten und Graph-Aufrufe ausführen, laufen innerhalb von
        Use-GovernanceSession. Die Prüfung verhindert, dass ein Aufruf mit der Sitzung des Masters versehentlich im
        Tenant eines Members landet oder umgekehrt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if (-not [object]::ReferenceEquals($script:ActiveSession, $Session)) {
        throw (
            "Der Aufruf für den Tenant '$($Session.TenantFqdn)' läuft nicht in der zugehörigen Governance-Sitzung. " +
            'Graph-Aufrufe müssen innerhalb von Use-GovernanceSession mit derselben Sitzung stehen.'
        )
    }
}

function Assert-SessionKind {
    <#
    .SYNOPSIS
        Stellt sicher, dass die aktive Sitzung die erwartete Art hat (Master oder Member), bevor ein Aufruf folgt.
    .DESCRIPTION
        Die Governance-Funktionen ohne Sitzungsparameter lesen oder schreiben im Tenant der aktiven Sitzung. Eine
        Einladung wird nur im Member angelegt, Einstellungen, Beziehungen und die Bestätigung der Einladung gehören
        in den Master. Die Prüfung verhindert, dass ein Aufruf im falschen Tenant landet; ohne aktive Sitzung
        stoppt sie ebenfalls.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [string] $Operation
    )

    $active = $script:ActiveSession

    if ($null -eq $active) {
        throw (
            "$Operation wurde ohne aktive Governance-Sitzung aufgerufen. Der Aufruf muss innerhalb von " +
            "Use-GovernanceSession mit der $Kind-Sitzung stehen."
        )
    }

    if ($active.Kind -ne $Kind) {
        throw (
            "$Operation gehört in die $Kind-Sitzung; aktiv ist aber die $($active.Kind)-Sitzung für den Tenant " +
            "'$($active.TenantFqdn)'. Der Aufruf wurde nicht gesendet."
        )
    }
}

# ---------------------------------------------------------------------------
# Microsoft Graph
# ---------------------------------------------------------------------------

$script:MasterForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Master greift keine ausreichende Verzeichnisrolle ('Tenant Governance " +
    "Administrator' oder 'Global Administrator'). Ist die Rolle in PIM aktiv, enthält das Zugriffstoken sie " +
    'möglicherweise nicht: Rollen stehen im Claim wids und werden nur bei der Ausstellung eines Tokens ' +
    'übernommen. Weitere mögliche Ursachen: PIM-Replikation noch ausstehend, Aktivierung durch -WhatIf ' +
    'übersprungen oder fehlende Administratoreinwilligung für die TenantGovernance-Berechtigungen.'
)
$script:MemberForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Member greift weder die Rolle 'Tenant Governance Administrator' noch " +
    "'Global Administrator'. Ist die Rolle in PIM aktiv, enthält das Zugriffstoken sie möglicherweise nicht " +
    '(Claim wids). Weitere mögliche Ursachen: PIM-Replikation noch ausstehend oder fehlende ' +
    'Administratoreinwilligung für TenantGovernance-Invitation.ReadWrite.All.'
)

function Get-GraphErrorText {
    <#
    .SYNOPSIS
        Liefert die Fehlermeldung und, falls vorhanden, den Fehlertext der Graph-Antwort als eine Zeichenfolge.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $text = [string] $ErrorRecord.Exception.Message

    if ($ErrorRecord.ErrorDetails) {
        $text += ' ' + [string] $ErrorRecord.ErrorDetails.Message
    }

    return Protect-SensitiveText -Value $text
}

function Get-GraphHeaderValue {
    <#
    .SYNOPSIS
        Liest einen Response-Header fallunabhängig aus Hashtable, Dictionary oder PSObject.
    #>
    param(
        [AllowNull()]
        [object] $Headers,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Headers) {
        return ''
    }

    if ($Headers -is [System.Collections.IDictionary]) {
        foreach ($key in $Headers.Keys) {
            if ([string] $key -ieq $Name) {
                return ([string[]] @($Headers[$key]) -join ',')
            }
        }
    }

    $property = $Headers.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1

    if ($null -ne $property) {
        return ([string[]] @($property.Value) -join ',')
    }

    if ($Headers -is [System.Collections.IEnumerable] -and $Headers -isnot [string]) {
        foreach ($item in @($Headers)) {
            $key = [string] (Get-SafeProperty -InputObject $item -Name 'Key')
            $value = Get-SafeProperty -InputObject $item -Name 'Value'

            if ($key -ieq $Name) {
                return ([string[]] @($value) -join ',')
            }
        }
    }

    return ''
}

function Get-GraphErrorInfo {
    <#
    .SYNOPSIS
        Extrahiert error.code und error.message aus einer Graph-Antwort oder einem ErrorRecord.
    #>
    param(
        [AllowNull()]
        [object] $Value,

        [string] $FallbackMessage = ''
    )

    $body = $Value

    if ($Value -is [System.Management.Automation.ErrorRecord]) {
        $body = Get-SafeProperty -InputObject $Value.ErrorDetails -Name 'Message'

        if ([string]::IsNullOrWhiteSpace([string] $body)) {
            $body = [string] $Value.Exception.Message
        }
    }
    elseif ($Value -is [System.Net.Http.HttpResponseMessage]) {
        try {
            $body = $Value.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        catch {
            $body = $null
        }
    }

    if ($body -is [string]) {
        try {
            $body = $body | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            return [pscustomobject]@{
                Code    = ''
                Message = Protect-SensitiveText -Value ([string] $body)
            }
        }
    }

    $errorObject = Get-SafeProperty -InputObject $body -Name 'error'

    if ($null -eq $errorObject) {
        $errorObject = $body
    }

    $code = [string] (Get-SafeProperty -InputObject $errorObject -Name 'code')
    $message = [string] (Get-SafeProperty -InputObject $errorObject -Name 'message')

    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = $FallbackMessage
    }

    return [pscustomobject]@{
        Code    = Protect-SensitiveText -Value $code
        Message = Protect-SensitiveText -Value $message
    }
}

function New-GraphHttpErrorRecord {
    <#
    .SYNOPSIS
        Erzeugt für eine HTTP-Fehlerantwort ein ErrorRecord mit Statuscode, error.code und error.message.
    .DESCRIPTION
        Get-GraphErrorText, Get-GraphErrorInfo und Test-GraphForbidden werten Fehler anhand dieses ErrorRecords aus.
    #>
    param(
        [Parameter(Mandatory)]
        [int] $StatusCode,

        [string] $Code,

        [string] $Message
    )

    $reason = try {
        ([System.Net.HttpStatusCode] $StatusCode).ToString()
    }
    catch {
        'Error'
    }
    $exception = [System.Net.Http.HttpRequestException]::new(
        "Response status code does not indicate success: $StatusCode ($reason)."
    )
    $errorId = if ([string]::IsNullOrWhiteSpace($Code)) { 'GraphHttpError' } else { $Code }
    $record = [System.Management.Automation.ErrorRecord]::new(
        $exception,
        $errorId,
        [System.Management.Automation.ErrorCategory]::InvalidOperation,
        $null
    )
    $record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new(
        (@{ error = @{ code = $errorId; message = $Message } } | ConvertTo-Json -Compress)
    )

    return $record
}

function Test-GraphForbidden {
    <#
    .SYNOPSIS
        Erkennt einen HTTP-403-Fehler (Zugriff verweigert) einer Graph-Anfrage.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $text = Get-GraphErrorText -ErrorRecord $ErrorRecord

    return [bool] ($text -match '(?i)\b403\b|Forbidden|Authorization_RequestDenied|AccessDenied|Insufficient privileges')
}

function Get-GraphStatusCode {
    <#
    .SYNOPSIS
        Liefert den HTTP-Statuscode, den Invoke-Graph an einem Fehler vermerkt hat; 0 ohne HTTP-Antwort.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $data = $ErrorRecord.Exception.Data

    if ($null -ne $data -and $data.Contains('GraphStatusCode')) {
        return [int] $data['GraphStatusCode']
    }

    return 0
}

function Get-GraphFailureMessage {
    <#
    .SYNOPSIS
        Bildet aus einem Graph-Fehler eine lesbare Meldung; HTTP 403 wird durch den übergebenen Hinweis ergänzt.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $ForbiddenMessage = ''
    )

    if ($ForbiddenMessage -and (Test-GraphForbidden -ErrorRecord $ErrorRecord)) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord
        $actual = "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"

        return "Microsoft Graph meldet HTTP 403: $actual. Mögliche Ursachen (Hinweise): $ForbiddenMessage"
    }

    return (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
}

function Invoke-Graph {
    <#
    .SYNOPSIS
        Führt eine Graph-Anfrage über die AzureApiEngine aus (einzige Stelle mit Invoke-AzureApiRequest).
    .DESCRIPTION
        Tenant und Engine stammen aus der aktiven Sitzung (Use-GovernanceSession); ohne Sitzung stoppt die Funktion
        mit einem Fehler. Unter -WhatIf sind nur lesende Aufrufe (GET) zulässig.

        Die Engine versucht jede Anfrage genau einmal. Die gezielten Wiederholungen liegen hier:
          - HTTP 429 (Drosselung),
          - der Fehler "Group <id> does not exist" (frisch angelegte Gruppen sind dem Governance-Dienst kurz
            unbekannt),
          - HTTP 404 beim Lesen von governanceInvitations und governanceRequests (Propagation nach dem Anlegen),
          - einmalig HTTP 403 auf /tenantGovernance/-Aufrufe nach einer Rollenaktivierung dieser Sitzung
            (Verzeichnisreplikation; siehe ForbiddenRetryRemaining der Sitzung).
        Wartezeit 4, 8, 16, danach 30 Sekunden, höchstens 7 Versuche; Retry-After wird nicht ausgewertet. Jeder
        andere Fehler, auch ein gewöhnliches HTTP 403, wird sofort weitergegeben.

        Ein geöffneter Schutzschalter (Circuit Breaker) der Engine und Übertragungsfehler ohne HTTP-Antwort führen
        nicht zu Wiederholungen, sondern zu einem Fehler mit klarer Meldung. Fehler mit HTTP-Antwort werden als
        ErrorRecord mit Statuscode, error.code und error.message ausgelöst; Get-GraphErrorText und
        Get-GraphErrorInfo werten sie aus.
    .PARAMETER Body
        Optional. Wird mit ConvertTo-Json (Tiefe 30) als application/json gesendet; ein Text gilt als fertiges JSON.
    .PARAMETER Headers
        Optional. Zusätzliche Anfrage-Header.
    .OUTPUTS
        Der Antwortkörper als PSObject (bei Listen mit value und @odata.nextLink); bei HTTP 204 nichts.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [hashtable] $Headers
    )

    $session = $script:ActiveSession

    if ($null -eq $session) {
        throw (
            'Invoke-Graph wurde ohne aktive Governance-Sitzung aufgerufen. Jeder Graph-Aufruf muss innerhalb von ' +
            'Use-GovernanceSession laufen, damit der Tenant eindeutig ist.'
        )
    }

    if ($WhatIfPreference -and $Method -ne 'GET') {
        throw "Unter -WhatIf sind nur lesende Graph-Aufrufe zulässig; $Method $Uri wurde nicht gesendet."
    }

    $requestParameters = @{
        Engine         = $session.Engine
        TenantId       = $session.TenantId
        Url            = $Uri
        Method         = $Method
        TimeoutSeconds = $script:GraphRequestTimeoutSeconds
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = if ($Body -is [string]) {
            $Body
        }
        else {
            ConvertTo-Json -InputObject $Body -Depth 30 -Compress
        }
    }

    if ($PSBoundParameters.ContainsKey('Headers')) {
        $requestParameters.Headers = $Headers
    }

    # Frisch angelegte Einladungen und Requests sind für Lesezugriffe zunächst nicht überall sichtbar.
    $propagationRead = ($Method -eq 'GET') -and ($Uri -match '/tenantGovernance/governance(Invitations|Requests)')
    $tenantGovernanceCall = $Uri -match '/tenantGovernance/'
    $maximumAttempts = $script:GraphMaximumAttempts
    $maximumRetries = $maximumAttempts - 1

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        try {
            $results = @(Invoke-AzureApiRequest @requestParameters)
        }
        catch {
            $detail = Protect-SensitiveText -Value $_.Exception.Message

            throw (
                "Die Anfrage $Method $Uri an Microsoft Graph wurde nicht abgeschlossen (Zeitüberschreitung nach " +
                "$($script:GraphRequestTimeoutSeconds) Sekunden oder Abbruch): $detail"
            )
        }

        $failed = @($results | Where-Object { -not $_.Success })
        $reference = if ($failed.Count -gt 0) {
            $failed[0]
        }
        elseif ($results.Count -gt 0) {
            $results[0]
        }
        else {
            $null
        }

        if ($null -eq $reference) {
            throw "Die AzureApiEngine hat keine Antwort für $Method $Uri geliefert."
        }

        if ($reference.Success) {
            return $reference.Body
        }

        $statusCode = [int] $reference.StatusCode
        $engineError = Protect-SensitiveText -Value $reference.Error

        if ($statusCode -eq 0 -and $engineError -match 'Circuit breaker is open') {
            throw (
                "Der Schutzschalter (Circuit Breaker) der AzureApiEngine ist für den Tenant '$($session.TenantFqdn)' " +
                'geöffnet, nachdem mehrere Anfragen nacheinander mit einem HTTP-Fehler endeten. ' +
                "$Method $Uri wurde nicht gesendet; es erfolgt kein erneuter Versuch."
            )
        }

        if ($statusCode -eq 0) {
            throw (
                "Microsoft Graph war nicht erreichbar oder die Anfrage wurde abgebrochen ($Method $Uri): " +
                "$engineError"
            )
        }

        $fallbackMessage = if ($engineError) { $engineError } else { "HTTP $statusCode" }
        $errorInfo = Get-GraphErrorInfo -Value $reference.Body -FallbackMessage $fallbackMessage
        $message = $errorInfo.Message

        if ($message.Length -gt 600) {
            $message = $message.Substring(0, 600) + '…'
        }

        $requestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'request-id'

        if ($requestId) {
            $message += " (request-id: $requestId)"
        }

        $record = New-GraphHttpErrorRecord -StatusCode $statusCode -Code $errorInfo.Code -Message $message
        $record.Exception.Data['GraphStatusCode'] = $statusCode
        $errorText = Get-GraphErrorText -ErrorRecord $record

        $throttled = $statusCode -eq 429
        # Frisch angelegte Gruppen sind dem Governance-Dienst erst nach einiger Zeit bekannt.
        $groupNotReplicated = $errorText -match '(?i)Group\s+[0-9a-f-]{36}\s+does not exist'
        $notYetVisible = $propagationRead -and ($statusCode -eq 404)
        $forbiddenAfterActivation = (
            $statusCode -eq 403 -and $tenantGovernanceCall -and [int] $session.ForbiddenRetryRemaining -gt 0
        )
        $retryable = $throttled -or $groupNotReplicated -or $notYetVisible -or $forbiddenAfterActivation

        if (-not $retryable -or $attempt -eq $maximumAttempts) {
            throw $record
        }

        $delay = [int] [Math]::Min($script:GraphMaximumDelaySeconds, [Math]::Pow(2, $attempt + 1))

        if ($throttled) {
            $reason = 'Graph-Drosselung erkannt'
        }
        elseif ($groupNotReplicated) {
            $reason = 'Eine neu angelegte Gruppe ist noch nicht repliziert'
        }
        elseif ($notYetVisible) {
            $reason = 'Die Ressource ist noch nicht sichtbar (Propagation)'
        }
        else {
            $session.ForbiddenRetryRemaining = [int] $session.ForbiddenRetryRemaining - 1
            $reason = 'HTTP 403 kurz nach der PIM-Rollenaktivierung (Verzeichnisreplikation); einmaliger weiterer Versuch'
        }

        Write-Log -Level WARN -Message "$reason. Erneuter Versuch in $delay Sekunden ($attempt/$maximumRetries)."
        Start-Sleep -Seconds $delay
    }
}

function Get-GraphCollection {
    <#
    .SYNOPSIS
        Liest alle Seiten einer Graph-Liste (@odata.nextLink) und liefert die Elemente.
    .DESCRIPTION
        Aufruf immer mit @(...), damit auch eine leere oder einelementige Liste ein Array ergibt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [hashtable] $Headers
    )

    $pageUri = $Uri

    while ($pageUri) {
        $requestParameters = @{
            Method = 'GET'
            Uri    = $pageUri
        }

        if ($PSBoundParameters.ContainsKey('Headers')) {
            $requestParameters.Headers = $Headers
        }

        $page = Invoke-Graph @requestParameters

        foreach ($item in @(Get-SafeArray -InputObject $page -Name 'value')) {
            $item
        }

        $nextLink = Get-SafeProperty -InputObject $page -Name '@odata.nextLink'
        $pageUri = if ($nextLink) { [string] $nextLink } else { $null }
    }
}

# ---------------------------------------------------------------------------
# PIM-Rollenprüfung und Selbstaktivierung (Microsoft Graph v1.0)
# ---------------------------------------------------------------------------

function Get-SignedInPrincipalId {
    <#
    .SYNOPSIS
        Ermittelt die Objekt-ID (principalId) des angemeldeten Kontos über GET /v1.0/me.
    .DESCRIPTION
        Bei gruppenbasierten PIM-Berechtigungen (GOV-PIE-*) kann principalId auf der Berechtigungsinstanz auf die
        Gruppe zeigen; selfActivate verlangt jedoch immer die Objekt-ID des angemeldeten Benutzers.
    #>
    $me = Invoke-Graph -Method GET -Uri ($script:MeEndpoint + '?$select=id,userPrincipalName')
    $principalId = [string] (Get-SafeProperty -InputObject $me -Name 'id')

    if ($principalId -notmatch $script:GuidPattern) {
        throw 'Die Objekt-ID des angemeldeten Kontos konnte über /me nicht ermittelt werden.'
    }

    return [pscustomobject]@{
        Id                = $principalId
        UserPrincipalName = [string] (Get-SafeProperty -InputObject $me -Name 'userPrincipalName')
    }
}

function Test-ScheduleInstanceValid {
    <#
    .SYNOPSIS
        Prüft, ob eine aktive oder berechtigte PIM-Zeitplaninstanz aktuell gültig und tenantweit ('/') ist.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $scopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ($scopeId -and $scopeId -ne '/') {
        return $false
    }

    $startUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')

    if ($null -ne $startUtc -and $startUtc -gt $ReferenceUtc.AddMinutes(2)) {
        return $false
    }

    $endUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')

    if ($null -ne $endUtc -and $endUtc -le $ReferenceUtc) {
        return $false
    }

    return $true
}

function ConvertTo-ScheduleRoleEntry {
    <#
    .SYNOPSIS
        Liest roleDefinitionId und Rollenname aus einer PIM-Zeitplaninstanz mit expandiertem roleDefinition.
    .DESCRIPTION
        Der Rollenname stammt aus dem expandierten roleDefinition ($expand=roleDefinition($select=id,displayName)).
        Es gibt keine fest hinterlegten Rollen-IDs: Fehlt der Anzeigename, bleibt RoleName leer, und die Instanz
        passt zu keiner gesuchten Rolle.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance
    )

    $roleDefinition = Get-SafeProperty -InputObject $Instance -Name 'roleDefinition'
    $roleDefinitionId = [string] (Get-SafeProperty -InputObject $Instance -Name 'roleDefinitionId')

    if (-not $roleDefinitionId -and $null -ne $roleDefinition) {
        $roleDefinitionId = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'id')
    }

    $displayName = ''

    if ($null -ne $roleDefinition) {
        $displayName = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'displayName')
    }

    $directoryScopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ([string]::IsNullOrWhiteSpace($directoryScopeId)) {
        $directoryScopeId = '/'
    }

    return [pscustomobject]@{
        InstanceId       = [string] (Get-SafeProperty -InputObject $Instance -Name 'id')
        RoleDefinitionId = $roleDefinitionId
        RoleName         = $displayName
        DirectoryScopeId = $directoryScopeId
        MemberType       = [string] (Get-SafeProperty -InputObject $Instance -Name 'memberType')
        StartUtc         = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')
        EndUtc           = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')
    }
}

function Get-GovernanceRoleInstance {
    <#
    .SYNOPSIS
        Liest die aktiven oder berechtigten PIM-Zuweisungen des angemeldeten Kontos für die Governance-Rollen.
    .DESCRIPTION
        Ein Aufruf liest die vollständige Liste über v1.0 roleAssignmentScheduleInstances bzw.
        roleEligibilityScheduleInstances mit filterByCurrentUser(on='principal') (direkt und über Gruppen geerbt)
        und liefert die aktuell gültigen, tenantweiten Einträge der beiden Rollen 'Tenant Governance Administrator'
        und 'Global Administrator'. Die Rollen-IDs stammen aus dem expandierten roleDefinition (Anzeigename); es gibt
        weder fest hinterlegte IDs noch eine Rollenauswahl durch den Aufrufer. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Active', 'Eligible')]
        [string] $Kind
    )

    $endpoint = if ($Kind -eq 'Active') {
        $script:RoleAssignmentInstancesEndpoint
    }
    else {
        $script:RoleEligibilityInstancesEndpoint
    }
    $uri = $endpoint + '?$expand=roleDefinition($select=id,displayName)'
    $now = [DateTime]::UtcNow

    foreach ($instance in @(Get-GraphCollection -Uri $uri)) {
        if ($null -eq $instance -or -not (Test-ScheduleInstanceValid -Instance $instance -ReferenceUtc $now)) {
            continue
        }

        $entry = ConvertTo-ScheduleRoleEntry -Instance $instance

        foreach ($governanceRoleName in $script:GovernanceRoleNames) {
            if ($entry.RoleName -and [string]::Equals($entry.RoleName, $governanceRoleName, [System.StringComparison]::OrdinalIgnoreCase)) {
                $entry
                break
            }
        }
    }
}

function Resolve-GovernanceRole {
    <#
    .SYNOPSIS
        Wählt die Rolle in fester Reihenfolge; die Funktion liest nichts und ist für Master und Member gleich.
    .DESCRIPTION
        Reihenfolge je Tenant:
          a. 'Tenant Governance Administrator' aktiv: verwenden (UseActive).
          b. 'Tenant Governance Administrator' berechtigt: aktivieren (Activate).
          c. 'Global Administrator' aktiv: verwenden (UseActive).
          d. 'Global Administrator' berechtigt: aktivieren (Activate), IsFallback ist dann gesetzt.
          e. Keine der Rollen: Decision None.
        Sind beide Rollen nur berechtigt, wird 'Tenant Governance Administrator' aktiviert. Ist 'Tenant Governance
        Administrator' nur berechtigt und 'Global Administrator' aktiv, wird ebenfalls 'Tenant Governance
        Administrator' aktiviert und 'Global Administrator' nicht verwendet. Die Einträge stammen aus
        Get-GovernanceRoleInstance.
    .OUTPUTS
        PSCustomObject mit Decision, RoleName, RoleDefinitionId, DirectoryScopeId, IsFallback, Entry und
        ActiveEntries (bei UseActive alle aktiven Einträge der gewählten Rolle).
    #>
    param(
        [object[]] $ActiveRoles = @(),

        [object[]] $EligibleRoles = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    foreach ($governanceRoleName in $script:GovernanceRoleNames) {
        $active = @($ActiveRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $eligible = @($EligibleRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $decision = ''
        $entry = $null

        if ($active.Count -gt 0) {
            $decision = 'UseActive'
            $entry = $active[0]
        }
        elseif ($eligible.Count -gt 0) {
            $decision = 'Activate'
            $entry = $eligible[0]
        }

        if ($decision) {
            return [pscustomobject]@{
                Decision         = $decision
                RoleName         = $governanceRoleName
                RoleDefinitionId = [string] $entry.RoleDefinitionId
                DirectoryScopeId = [string] $entry.DirectoryScopeId
                IsFallback       = ($governanceRoleName -ne $script:PrimaryGovernanceRoleName)
                Entry            = $entry
                ActiveEntries    = if ($decision -eq 'UseActive') { $active } else { @() }
            }
        }
    }

    return [pscustomobject]@{
        Decision         = 'None'
        RoleName         = ''
        RoleDefinitionId = ''
        DirectoryScopeId = ''
        IsFallback       = $false
        Entry            = $null
        ActiveEntries    = @()
    }
}

function Get-RoleEndUtc {
    <#
    .SYNOPSIS
        Liefert das späteste Ende (UTC) unter allen aktiven Einträgen einer Rolle; $null bedeutet unbefristet.
    .DESCRIPTION
        Eine Rolle kann über mehrere aktive Zuweisungen bestehen, direkt und über Gruppen. Das späteste Ende zählt.
        Hat eine der Zuweisungen kein Ende, ist die Rolle unbefristet und begrenzt die Laufzeit nicht.
    #>
    param(
        [object[]] $Entries = @()
    )

    $latest = $null

    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) {
            continue
        }

        if ($null -eq $entry.EndUtc) {
            return $null
        }

        if ($null -eq $latest -or $entry.EndUtc -gt $latest) {
            $latest = $entry.EndUtc
        }
    }

    return $latest
}

function Get-PimFailureMessage {
    <#
    .SYNOPSIS
        Übersetzt typische PIM-Graph-Fehler (Richtlinienverstöße, fehlender Admin-Consent) in klare Hinweise.
    .DESCRIPTION
        -RoleEntry ist der aufgelöste Rolleneintrag (Resolve-GovernanceRole); ohne Eintrag sprechen die Hinweise
        allgemein von der Governance-Rolle.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [AllowNull()]
        [object] $RoleEntry = $null,

        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes
    )

    $roleText = if ($null -ne $RoleEntry -and $RoleEntry.RoleName) { [string] $RoleEntry.RoleName } else { 'Governance-Rolle' }
    $text = (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()

    if ($text -match '(?i)ExpirationRule|maximum\s+allowed\s+duration|maximal\s+zulässige\s+Dauer') {
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' wurde abgelehnt (ExpirationRule): Die angeforderte " +
            "Dauer von $DurationMinutes Minuten überschreitet die in der PIM-Richtlinie erlaubte Höchstdauer. " +
            'Bitte -RoleActivationDurationMinutes verringern.'
        )
    }

    if ($text -match '(?i)MfaRule|AuthenticationContext|Multi-Factor|claims') {
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' verlangt MFA oder einen Conditional-Access-" +
            'Authentifizierungskontext, der in dieser Anmeldesitzung nicht erfüllt ist. Bitte mit MFA anmelden ' +
            'oder die Rolle vorab im Entra Admin Center aktivieren.'
        )
    }

    if ($text -match '(?i)TicketingRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' Ticketangaben (TicketingRule). " +
            'Bitte -RoleActivationTicketNumber und -RoleActivationTicketSystem angeben.'
        )
    }

    if ($text -match '(?i)JustificationRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' eine Begründung (JustificationRule). " +
            'Bitte -RoleActivationJustification angeben.'
        )
    }

    if ($text -match '(?i)EligibilityRule|RoleEligibilityScheduleRequest|not\s+eligible|SubjectNotFound') {
        return (
            "Für das angemeldete Konto besteht keine gültige PIM-Berechtigung (eligible) für die Rolle " +
            "'$roleText'."
        )
    }

    if (Test-GraphForbidden -ErrorRecord $ErrorRecord) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $text
        return (
            "Microsoft Graph meldet HTTP 403 beim Prüfen oder Aktivieren der PIM-Rolle: " +
            "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. Mögliche Ursachen: " +
            'fehlende Administratoreinwilligung für RoleEligibilitySchedule.Read.Directory bzw. ' +
            'RoleAssignmentSchedule.ReadWrite.Directory, falscher Tenant oder noch nicht wirksame Aktivierung.'
        )
    }

    return $text
}

function Enable-GovernancePimRole {
    <#
    .SYNOPSIS
        Aktiviert eine berechtigte Entra-Rolle für das angemeldete Konto per PIM (POST v1.0 selfActivate).
    .DESCRIPTION
        Sendet einen unifiedRoleAssignmentScheduleRequest mit action = 'selfActivate' für den aufgelösten
        Rolleneintrag (-RoleEntry aus Resolve-GovernanceRole). Wurde die Rolle parallel bereits aktiviert (HTTP 400
        RoleAssignmentExists), wird dies als Erfolg behandelt. Wartet der Antrag auf eine Genehmigung
        (PendingApproval / PendingAdminDecision), bricht die Funktion mit einem klaren Hinweis ab. Richtlinienfehler
        (ExpirationRule, MfaRule, TicketingRule) übersetzt Get-PimFailureMessage.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [ValidateRange(30, 1440)]
        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = ''
    )

    $roleText = [string] $RoleEntry.RoleName
    $roleDefinitionId = [string] $RoleEntry.RoleDefinitionId

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Aktivierung: $PrincipalId"
    }

    if ($roleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Aktivierung: $roleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace([string] $RoleEntry.DirectoryScopeId)) { '/' } else { [string] $RoleEntry.DirectoryScopeId }
    $isoDuration = [System.Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes($DurationMinutes))

    $body = [ordered]@{
        action           = 'selfActivate'
        principalId      = $PrincipalId
        roleDefinitionId = $roleDefinitionId
        directoryScopeId = $scope
        justification    = $Justification
        scheduleInfo     = [ordered]@{
            startDateTime = [DateTime]::UtcNow.ToString('o')
            expiration    = [ordered]@{
                type     = 'AfterDuration'
                duration = $isoDuration
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TicketNumber) -or -not [string]::IsNullOrWhiteSpace($TicketSystem)) {
        $body['ticketInfo'] = [ordered]@{
            ticketNumber = $TicketNumber
            ticketSystem = $TicketSystem
        }
    }

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body $body
    }
    catch {
        $errorText = Get-GraphErrorText -ErrorRecord $_

        if ($errorText -match '(?i)\bRoleAssignmentExists\b|role assignment already exists|Rollenzuweisung ist bereits vorhanden') {
            return [pscustomobject]@{
                RequestId     = ''
                Status        = 'Provisioned'
                AlreadyActive = $true
            }
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleEntry $RoleEntry -DurationMinutes $DurationMinutes
        throw $failure
    }

    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')

    if ($status -in @('PendingApproval', 'PendingAdminDecision')) {
        throw (
            "Die PIM-Aktivierung der Rolle '$roleText' erfordert eine Genehmigung und wartet auf Freigabe " +
            "(Status: $status, Request-ID: $requestId). Bitte nach der Genehmigung erneut starten."
        )
    }

    if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked')) {
        throw "Die PIM-Aktivierung der Rolle '$roleText' wurde nicht gewährt (Status: $status, Request-ID: $requestId)."
    }

    return [pscustomobject]@{
        RequestId     = $requestId
        Status        = $status
        AlreadyActive = $false
    }
}

function Wait-GovernanceRoleActivation {
    <#
    .SYNOPSIS
        Wartet nach selfActivate mit kurzem Backoff, bis die Rolle unter roleAssignmentScheduleInstances aktiv ist.
    .DESCRIPTION
        Liest die aktiven Zuweisungen, bis ein Eintrag mit der Rollen-ID des aufgelösten Rolleneintrags erscheint,
        und liefert dann alle aktiven Einträge dieser Rolle (für das späteste Ende). Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $active = @(Get-GovernanceRoleInstance -Kind Active | Where-Object { $_.RoleDefinitionId -eq $RoleEntry.RoleDefinitionId })

        if ($active.Count -gt 0) {
            return $active
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Aktivierung: Die Rolle '$roleText' ist nach $TimeoutSeconds " +
                'Sekunden noch nicht als aktive Rollenzuweisung sichtbar.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Bereitstellung der aktivierten PIM-Rolle '$roleText' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

# ---------------------------------------------------------------------------
# Rolle, Token und Laufzeit je Tenant
# ---------------------------------------------------------------------------

function Test-GovernanceAccess {
    <#
    .SYNOPSIS
        Liest einmal die Tenant-Governance-API des Tenants und meldet den HTTP-Status, ohne selbst abzubrechen.
    .DESCRIPTION
        Master: GET /directory/tenantGovernance/settings. Member: GET governanceInvitations, gefiltert auf den
        eigenen Tenant. Jeder HTTP-403 zählt für den Schutzschalter der Engine als Fehler; Initialize-GovernanceRole
        liest deshalb genau einmal vor einer Aktivierung und, wenn das Token ersetzt wurde, einmal danach. Der
        Aufruf erfolgt innerhalb der Governance-Sitzung des Tenants.
    .OUTPUTS
        PSCustomObject mit Success, StatusCode (0 ohne HTTP-Antwort) und Message.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    Assert-ActiveSession -Session $Session

    if ($Session.Kind -eq 'Master') {
        $uri = $script:SettingsEndpoint
        $forbiddenMessage = $script:MasterForbiddenMessage
    }
    else {
        $filter = "governedTenantId eq '$($Session.TenantId)'"
        $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, [uri]::EscapeDataString($filter)
        $forbiddenMessage = $script:MemberForbiddenMessage
    }

    try {
        $null = Invoke-Graph -Method GET -Uri $uri
    }
    catch {
        return [pscustomobject]@{
            Success    = $false
            StatusCode = Get-GraphStatusCode -ErrorRecord $_
            Message    = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $forbiddenMessage
        }
    }

    return [pscustomobject]@{
        Success    = $true
        StatusCode = 200
        Message    = ''
    }
}

function Update-GovernanceSessionToken {
    <#
    .SYNOPSIS
        Meldet ein zweites Mal an (neuer MSAL-Client), damit das Token die Rolle im Claim wids enthält.
    .DESCRIPTION
        Rollen stehen im Claim wids und werden nur bei der Ausstellung eines Tokens übernommen. Das Token, das die
        Engine hält, enthält eine danach aktivierte Rolle deshalb nicht. Die zweite interaktive Anmeldung läuft über
        einen neuen MSAL-Client mit leerem Cache, der das alte Token nicht zurückgeben kann. Danach gelten dieselben
        Prüfungen wie nach jeder Anmeldung (Tenant, delegiertes Token, alle Scopes), und es muss dasselbe Konto wie
        bei der ersten Anmeldung sein; ein anderes Konto stoppt den Tenant. Fehlt die Rolle auch im neuen Token im
        Claim wids, stoppt der Tenant ebenfalls. Erst nach allen Prüfungen übernimmt die Engine das neue Token.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $RoleEntry
    )

    $fqdn = $Session.TenantFqdn
    $roleText = [string] $RoleEntry.RoleName
    $result = $null
    $failure = $null
    $Session.SignInCount++

    Write-Log -Message (
        "Das gehaltene Token für '$fqdn' enthält die Rolle '$roleText' nicht (Claim wids). Zweite Anmeldung: Bitte " +
        "im Browser mit demselben Konto '$($Session.Account)' anmelden und die Anmeldung vollständig abschließen."
    )

    try {
        $result = Request-EngineToken -Engine $Session.Engine -TenantId $Session.TenantId -NewClient
    }
    catch {
        $failure = $_
    }

    if ($null -eq $result) {
        Write-Log -Level WARN -Message "Sign-in did not complete for $fqdn"
        $detail = if ($null -ne $failure) {
            "Ursprünglicher Fehler: $(Protect-SensitiveText -Value $failure.Exception.Message)"
        }
        else {
            'Die Engine hat kein Token zurückgegeben.'
        }

        throw (
            "Die zweite Anmeldung am Tenant '$fqdn' ($($Session.TenantId)) wurde nicht abgeschlossen; es wurde kein " +
            "Token ausgestellt. Der Tenant wird nicht weiterverarbeitet. $detail"
        )
    }

    $claims = $result.Claims
    $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
    $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
    Write-Log -Message "Signed in as $accountText in $tenantText"

    $identityParameters = @{
        Claims            = $claims
        ExpectedTenantId  = $Session.TenantId
        TenantFqdn        = $fqdn
        RequiredScopes    = $Session.RequiredScopes
        ForbiddenTenantId = $Session.ForbiddenTenantId
        ExpectedAccount   = $Session.Account
    }
    Assert-TokenIdentity @identityParameters

    if ($claims.Wids -notcontains $RoleEntry.RoleDefinitionId) {
        throw (
            "Die Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens für '$fqdn'. Der " +
            'Tenant wird nicht weiterverarbeitet (Failed). Mögliche Ursachen: Die Aktivierung ist noch nicht ' +
            'wirksam, oder die Zuweisung wirkt nicht im Token.'
        )
    }

    $entryTenantId = [string] (Get-SafeProperty -InputObject $result.Entry -Name 'TenantId')
    $storeKey = if ([string]::IsNullOrWhiteSpace($entryTenantId)) { $Session.TenantId } else { $entryTenantId }
    $Session.Engine.SetTokenForTenantAndScope($storeKey, $script:GraphDefaultScope, $result.Entry)
    $Session.Claims = $claims

    Write-Log -Message "Das neue Token für '$fqdn' enthält die Rolle '$roleText' (Claim wids)."
}

function Assert-SessionLifetime {
    <#
    .SYNOPSIS
        Stoppt mit einer klaren Meldung, wenn Token oder Rolle weniger als 15 Minuten gültig bleiben.
    .DESCRIPTION
        Tokens werden nicht erneuert. Maßgeblich ist der frühere von zwei Zeitpunkten: der Ablauf des Tokens (Claim
        exp, nicht exp minus iat) und das Ende der aktiven Rolle (RoleEndUtc der Sitzung: das späteste Ende unter
        allen aktiven Zuweisungen der gewählten Rolle; $null bedeutet unbefristet).
    .OUTPUTS
        PSCustomObject mit RemainingMinutes, LimitedBy (Token oder Rolle) und LimitUtc.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [int] $MinimumMinutes = $script:MinimumRemainingMinutes
    )

    $fqdn = $Session.TenantFqdn
    $expires = if ($null -ne $Session.Claims) { $Session.Claims.Expires } else { $null }

    if ($null -eq $expires) {
        throw (
            "Die Gültigkeit des Tokens für den $($Session.Kind) '$fqdn' ist nicht lesbar (Claim exp fehlt). Der " +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    $tokenEnd = ([DateTime] $expires).ToUniversalTime()
    $limit = $tokenEnd
    $limitedBy = 'Token'
    $roleEnd = $Session.RoleEndUtc

    if ($null -ne $roleEnd -and ([DateTime] $roleEnd).ToUniversalTime() -lt $limit) {
        $limit = ([DateTime] $roleEnd).ToUniversalTime()
        $limitedBy = 'Rolle'
    }

    $remaining = $limit - [DateTime]::UtcNow
    $minutes = [Math]::Max(0, [int] [Math]::Floor($remaining.TotalMinutes))

    if ($remaining.TotalMinutes -lt $MinimumMinutes) {
        $roleText = if ($null -eq $roleEnd) { 'unbefristet' } else { Format-UtcAndLocalTime -Utc $roleEnd }

        throw (
            "Die Restlaufzeit für den $($Session.Kind) '$fqdn' beträgt nur $minutes Minuten; erforderlich sind " +
            "mindestens $MinimumMinutes. Begrenzt wird sie durch: $limitedBy. Token gültig bis " +
            "$(Format-UtcAndLocalTime -Utc $tokenEnd), Rolle aktiv bis $roleText. Tokens werden nicht erneuert; der " +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    return [pscustomobject]@{
        RemainingMinutes = $minutes
        LimitedBy        = $limitedBy
        LimitUtc         = $limit
    }
}

function Initialize-GovernanceRole {
    <#
    .SYNOPSIS
        Bereitet die Rolle eines angemeldeten Tenants vor: wählen, aktivieren, frisches Token, Zugriff und Laufzeit prüfen.
    .DESCRIPTION
        Für Master und Member gleich, nach der ersten Anmeldung (Connect-GovernanceTenant) und innerhalb von
        Use-GovernanceSession mit derselben Sitzung:
          1. PIM-Zustand lesen: /me, die aktiven Zuweisungen (ein Aufruf) und, falls 'Tenant Governance
             Administrator' nicht aktiv ist, die berechtigten (ein Aufruf).
          2. Rolle in fester Reihenfolge wählen (Resolve-GovernanceRole). Gibt es keine passende Rolle, bricht die
             Funktion mit Konto, Tenant und beiden Rollennamen ab. Wird 'Global Administrator' verwendet (aktiv oder
             zu aktivieren), meldet die Funktion eine Warnung, weil die Rolle weitreichender als nötig ist.
          3. Genau ein Lesezugriff auf die Tenant-Governance-API, bevor etwas aktiviert wird. Jeder HTTP-403 zählt
             für den Schutzschalter der Engine; bei einer nur berechtigten Rolle ist HTTP 403 hier erwartet.
          4. Berechtigte Rolle per PIM aktivieren (selfActivate) und die aktive Zuweisung abwarten. Unter -WhatIf
             entfällt die Aktivierung; die Sitzung meldet RoleSkippedByWhatIf.
          5. Frische des Tokens nur am Claim wids prüfen (nie iat gegen den Rollenbeginn). Fehlt die Rolle, folgt
             genau eine zweite Anmeldung mit demselben Konto (Update-GovernanceSessionToken).
          6. Wurde die Rolle aktiviert oder das Token ersetzt, folgt ein zweiter Lesezugriff, der HTTP 200 liefern
             muss. Nach einer Aktivierung durch das Skript ist dafür einmal HTTP 403 (Replikation) erlaubt.
          7. Ende der Rolle (das späteste Ende unter allen aktiven Zuweisungen der Rolle) festhalten und die
             Restlaufzeit prüfen (mindestens 15 Minuten).
        Ergebnis: Die Sitzung hält RoleName, RoleDefinitionId, RoleActivated, RoleEndUtc und RoleReady.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [ValidateRange(30, 1440)]
        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    Assert-ActiveSession -Session $Session

    if ($null -eq $Session.Claims) {
        throw (
            "Die Sitzung für den Tenant '$($Session.TenantFqdn)' ist nicht angemeldet; vor der Rollenvorbereitung " +
            'muss Connect-GovernanceTenant laufen.'
        )
    }

    $fqdn = $Session.TenantFqdn
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    try {
        $principal = Get-SignedInPrincipalId
        $activeRoles = @(Get-GovernanceRoleInstance -Kind Active)
        $eligibleRoles = @()
        $primaryActive = @(
            $activeRoles | Where-Object { [string]::Equals([string] $_.RoleName, $script:PrimaryGovernanceRoleName, $comparison) }
        )

        if ($primaryActive.Count -eq 0) {
            $eligibleRoles = @(Get-GovernanceRoleInstance -Kind Eligible)
        }
    }
    catch {
        $failure = Get-PimFailureMessage -ErrorRecord $_
        throw "Die Prüfung der PIM-Rollen in '$fqdn' ist fehlgeschlagen: $failure"
    }

    $role = Resolve-GovernanceRole -ActiveRoles $activeRoles -EligibleRoles $eligibleRoles

    if ($role.Decision -eq 'None') {
        throw (
            "Das Konto '$($Session.Account)' besitzt im Tenant '$fqdn' ($($Session.TenantId)) weder eine aktive noch " +
            "eine in PIM aktivierbare Zuweisung für die Rollen '$($script:PrimaryGovernanceRoleName)' oder " +
            "'$($script:FallbackGovernanceRoleName)'. Ohne eine dieser Rollen können die Handshake-Operationen nicht " +
            'ausgeführt werden.'
        )
    }

    $Session.RoleName = $role.RoleName
    $Session.RoleDefinitionId = $role.RoleDefinitionId

    # Global Administrator ist weitreichender als nötig; ob aktiv oder zu aktivieren, die Verwendung wird gewarnt.
    if ($role.IsFallback) {
        $usage = if ($role.Decision -eq 'Activate') { 'ist berechtigt und wird aktiviert' } else { 'ist bereits aktiv und wird verwendet' }
        Write-Log -Level WARN -Message (
            "Rückfall auf '$($role.RoleName)' in '$fqdn': '$($script:PrimaryGovernanceRoleName)' ist weder aktiv " +
            "noch in PIM berechtigt. '$($role.RoleName)' $usage; die Rolle ist weitreichender als für den " +
            'Handshake nötig.'
        )
    }

    # Genau ein Lesezugriff vor einer Aktivierung: Bei einer nur berechtigten Rolle ist HTTP 403 erwartet.
    $heldTokenHasRole = $Session.Claims.Wids -contains $role.RoleDefinitionId
    $before = Test-GovernanceAccess -Session $Session
    $beforeLabel = if ($role.Decision -eq 'Activate') { ' vor der Aktivierung' } else { '' }

    if ($before.Success) {
        Write-Log -Message "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 200."
    }
    elseif ($before.StatusCode -eq 403 -and ($role.Decision -eq 'Activate' -or -not $heldTokenHasRole)) {
        Write-Log -Message (
            "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 403 (erwartet; die Rolle ist im gehaltenen " +
            'Token noch nicht wirksam).'
        )
    }
    else {
        throw "Der Governance-Lesezugriff in '$fqdn' ist mit der Rolle '$($role.RoleName)' fehlgeschlagen: $($before.Message)"
    }

    $activated = $false
    $activeEntries = @($role.ActiveEntries)

    if ($role.Decision -eq 'Activate') {
        $action = "PIM-Rolle aktivieren (Dauer: $DurationMinutes Minuten)"

        if (-not $PSCmdlet.ShouldProcess("$($role.RoleName) ($fqdn)", $action)) {
            Write-Log -Message (
                "WhatIf: Die Rolle '$($role.RoleName)' ist in $fqdn berechtigt, aber nicht aktiv, und würde für " +
                "$DurationMinutes Minuten aktiviert."
            )
            $Session.RoleSkippedByWhatIf = $true

            return
        }

        Write-Log -Message (
            "Die Rolle '$($role.RoleName)' ist in $fqdn noch nicht aktiv. Aktiviere sie über PIM für " +
            "$DurationMinutes Minuten..."
        )

        $enableParameters = @{
            PrincipalId     = $principal.Id
            RoleEntry       = $role.Entry
            DurationMinutes = $DurationMinutes
            Justification   = $Justification
            TicketNumber    = $TicketNumber
            TicketSystem    = $TicketSystem
        }
        $activation = Enable-GovernancePimRole @enableParameters
        $activeEntries = @(Wait-GovernanceRoleActivation -RoleEntry $role.Entry -TimeoutSeconds $ActivationTimeoutSeconds)
        $activated = -not $activation.AlreadyActive
        # Sofort festhalten: Scheitert ein späterer Schritt, ist die Rolle in PIM trotzdem aktiviert.
        $Session.RoleActivated = $activated
        $untilUtc = Get-RoleEndUtc -Entries $activeEntries
        $untilText = if ($null -ne $untilUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc)" } else { '' }

        if ($activated) {
            Write-Log -Message "PIM-Rolle '$($role.RoleName)' in $fqdn aktiviert (Status: $($activation.Status)$untilText)."
            $Session.ForbiddenRetryRemaining = 1
        }
        else {
            Write-Log -Message "Rolle '$($role.RoleName)' war in $fqdn bereits aktiv$untilText."
        }
    }
    else {
        $untilUtc = Get-RoleEndUtc -Entries $activeEntries
        $untilText = if ($null -ne $untilUtc) { " (gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc))" } else { '' }
        Write-Log -Message "Rolle '$($role.RoleName)' ist in $fqdn bereits aktiv$untilText und wird verwendet."
    }

    # Die Frische des Tokens zeigt allein der Claim wids; iat wird nie mit dem Rollenbeginn verglichen.
    $refreshed = $false

    if ($Session.Claims.Wids -contains $role.RoleDefinitionId) {
        Write-Log -Message "Das Zugriffstoken enthält die Rolle '$($role.RoleName)' (Claim wids)."
    }
    else {
        Update-GovernanceSessionToken -Session $Session -RoleEntry $role.Entry
        $refreshed = $true
    }

    if ($activated -or $refreshed) {
        $after = Test-GovernanceAccess -Session $Session

        if (-not $after.Success) {
            throw (
                "Der Governance-Lesezugriff in '$fqdn' schlägt auch mit der Rolle '$($role.RoleName)' im Token " +
                "fehl: $($after.Message)"
            )
        }

        Write-Log -Message "Governance-Lesezugriff in '$fqdn' mit der Rolle im Token: HTTP 200."
    }

    $Session.ForbiddenRetryRemaining = 0
    $Session.RoleActivated = $activated
    $Session.RoleEndUtc = Get-RoleEndUtc -Entries $activeEntries
    $lifetime = Assert-SessionLifetime -Session $Session
    $Session.RoleReady = $true

    $stateText = if ($activated) { 'neu aktiviert' } else { 'bereits aktiv' }
    Write-Log -Message (
        "Rolle '$($role.RoleName)' in ${fqdn}: $stateText; Restlaufzeit $($lifetime.RemainingMinutes) Minuten " +
        "(begrenzt durch: $($lifetime.LimitedBy)); Anmeldungen: $($Session.SignInCount)."
    )
}

# ---------------------------------------------------------------------------
# Governance-Aufrufe
# ---------------------------------------------------------------------------

function Get-GovernanceRelationship {
    <#
    .SYNOPSIS
        Liest die Governance-Beziehungen eines Members, an denen der angemeldete Tenant beteiligt ist.
    .DESCRIPTION
        Serverseitig wird nur nach governedTenantId gefiltert (einzelnes, dokumentiertes Prädikat); alle weiteren
        Bedingungen werden clientseitig geprüft. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [string] $GoverningTenantId = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceRelationship'

    foreach ($tenantId in @($GovernedTenantId, $GoverningTenantId)) {
        if ($tenantId -and $tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RelationshipsEndpoint, [uri]::EscapeDataString($filter)

    foreach ($relationship in @(Get-GraphCollection -Uri $uri)) {
        $governed = [string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')
        $governing = [string] (Get-SafeProperty -InputObject $relationship -Name 'governingTenantId')

        if ($governed -ne $GovernedTenantId) {
            continue
        }

        if ($GoverningTenantId -and $governing -ne $GoverningTenantId) {
            continue
        }

        $relationship
    }
}

function Test-ManagedRelationship {
    <#
    .SYNOPSIS
        Prüft, ob eine Beziehung für den Handshake zählt: aktiv, nicht automatisch angelegt (createdType
        'addOnTenant') und nicht auf Basis des Systemtemplates 'default'.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $status = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')

    return ($status -eq 'active') -and ($createdType -ne 'addOnTenant') -and ($policyId -ne 'default')
}

function Assert-InvitationsEnabled {
    <#
    .SYNOPSIS
        Bricht ab, wenn im Master (angemeldeter Tenant) Einladungen deaktiviert sind (canReceiveInvitations).
    .DESCRIPTION
        Die Einstellung ist standardmäßig aus. Das Skript liest sie nur; das Einschalten ist eine einmalige
        Einrichtung im Master (PATCH /directory/tenantGovernance/settings mit canReceiveInvitations = true und
        der Berechtigung TenantGovernance-Setting.ReadWrite.All). Der Aufruf gehört in die Master-Sitzung.
    #>
    Assert-SessionKind -Kind Master -Operation 'Assert-InvitationsEnabled'

    try {
        $setting = Invoke-Graph -Method GET -Uri $script:SettingsEndpoint
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        throw "Die Einstellung für Einladungen konnte im Master nicht gelesen werden: $failure"
    }

    $enabled = Get-SafeProperty -InputObject $setting -Name 'canReceiveInvitations' -Default $false

    if ($enabled -ne $true) {
        throw (
            'Im Master sind Einladungen deaktiviert (canReceiveInvitations = false), daher kann kein Member ' +
            'eine Einladung senden. Einstellung im Master aktivieren (PATCH ' +
            '/directory/tenantGovernance/settings mit canReceiveInvitations = true, Berechtigung ' +
            'TenantGovernance-Setting.ReadWrite.All) und das Skript erneut starten.'
        )
    }
}

function ConvertTo-InvitationObject {
    <#
    .SYNOPSIS
        Überführt eine Graph-Einladung in ein Objekt mit normalisierten Zeitstempeln (UTC).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    return [pscustomobject]@{
        Id                  = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId   = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId    = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        GoverningTenantName = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantName')
        GovernedTenantName  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantName')
        CreatedUtc          = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'createdDateTime')
        ExpirationUtc       = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
    }
}

function Get-GovernanceInvitation {
    <#
    .SYNOPSIS
        Liest die Einladungen eines Members an einen Master, die späteste Ablaufzeit zuerst.
    .DESCRIPTION
        Die Liste enthält Einladungen, bei denen der angemeldete Tenant Governing oder Governed Tenant ist.
        Serverseitig wird nur nach governedTenantId gefiltert (einzelnes, dokumentiertes Prädikat); Master,
        Member und Ablauf werden clientseitig geprüft. Mit -ValidOnly bleiben nur Einladungen, deren
        expirationDateTime in der Zukunft liegt. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $ValidOnly
    )

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow
    $invitations = [System.Collections.Generic.List[object]]::new()

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $invitation = ConvertTo-InvitationObject -Item $item

        if ($invitation.GoverningTenantId -ne $GoverningTenantId -or $invitation.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($ValidOnly -and ($null -eq $invitation.ExpirationUtc -or $invitation.ExpirationUtc -le $now)) {
            continue
        }

        $invitations.Add($invitation)
    }

    $invitations | Sort-Object -Property ExpirationUtc -Descending
}

function New-GovernanceInvitation {
    <#
    .SYNOPSIS
        Sendet im angemeldeten Tenant (Member) eine Governance-Einladung an den Master.
    .DESCRIPTION
        POST /directory/tenantGovernance/governanceInvitations (v1.0) mit governingTenantId als einziger
        Pflichteigenschaft; erwartet wird HTTP 201 mit dem Einladungsobjekt. Die Rolle 'Tenant Governance
        Administrator' ist nötig; ein HTTP 403 weist auf eine fehlende oder nicht aktivierte Rolle hin. Der Aufruf
        gehört in die Member-Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId
    )

    Assert-SessionKind -Kind Member -Operation 'New-GovernanceInvitation'

    if ($GoverningTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GoverningTenantId"
    }

    $body = [ordered]@{ governingTenantId = $GoverningTenantId }
    $response = Invoke-Graph -Method POST -Uri $script:InvitationsEndpoint -Body $body
    $invitation = ConvertTo-InvitationObject -Item $response

    if (-not $invitation.Id) {
        throw 'Die Antwort auf die Einladung enthält keine ID.'
    }

    return $invitation
}

function Confirm-GovernanceInvitation {
    <#
    .SYNOPSIS
        Bestätigt im Master (Graph, nicht die Statusdatei), dass die Einladung des Members sichtbar und gültig ist.
    .DESCRIPTION
        Wiederholt mit Backoff (2, 4, 8, 16, danach 30 Sekunden), weil neue Einladungen im Master erst nach einer
        Replikationsverzögerung erscheinen können. Ist die gemeldete Einladung nicht darunter, aber eine andere
        gültige Einladung desselben Members sichtbar, wird diese verwendet und eine Warnung ausgegeben.
        Nach Ablauf von -TimeoutSeconds ohne gültige Einladung wird $null geliefert. Der Aufruf gehört in die
        Master-Sitzung.
    .OUTPUTS
        Die Einladung (ConvertTo-InvitationObject) oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [string] $ExpectedInvitationId = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-GovernanceInvitation'

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $parameters = @{
            GoverningTenantId = $MasterTenantId
            GovernedTenantId  = $MemberTenantId
            ValidOnly         = $true
        }
        $invitations = @(Get-GovernanceInvitation @parameters)

        if ($invitations.Count -gt 0) {
            $reported = @($invitations | Where-Object { $_.Id -eq $ExpectedInvitationId })

            if ($reported.Count -gt 0) {
                return $reported[0]
            }

            if ($ExpectedInvitationId) {
                Write-Log -Level WARN -Message (
                    "Die gemeldete Einladung $ExpectedInvitationId ist im Master nicht sichtbar; " +
                    "verwendet wird die gültige Einladung $($invitations[0].Id)."
                )
            }

            return $invitations[0]
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            return $null
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Die Einladung ist im Master noch nicht sichtbar (Propagation, Versuch $attempt). " +
            "Erneuter Versuch in $wait Sekunden."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(30, $delay * 2)
    }
}

# ---------------------------------------------------------------------------
# Abgleich der Beziehungen mit den Templates (Phase 2, noch nicht eingebunden)
# ---------------------------------------------------------------------------

function ConvertTo-GovernanceVersion {
    <#
    .SYNOPSIS
        Wandelt eine Template- oder Snapshot-Version in ein Versionsobjekt um; bei Fehlern $null.
    .DESCRIPTION
        Graph liefert die Version als Text ('2', '1.0') oder als Zahl (1). Eine einzelne Ziffernfolge wird als
        '<n>.0' gelesen, damit '1' und '1.0' gleich sind.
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

function Compare-GovernanceVersion {
    <#
    .SYNOPSIS
        Vergleicht zwei Versionen (-1, 0 oder 1); $null, wenn eine Seite fehlt oder keine Version ist.
    #>
    param(
        [AllowNull()]
        [object] $Left,

        [AllowNull()]
        [object] $Right
    )

    $leftVersion = ConvertTo-GovernanceVersion -Value $Left
    $rightVersion = ConvertTo-GovernanceVersion -Value $Right

    if ($null -eq $leftVersion -or $null -eq $rightVersion) {
        return $null
    }

    return $leftVersion.CompareTo($rightVersion)
}

function Get-PolicySignature {
    <#
    .SYNOPSIS
        Erzeugt eine kanonische Signatur der Rollenzuweisungen und Anwendungen eines Templates oder
        policySnapshots.
    .DESCRIPTION
        Berücksichtigt je Zuweisung die Gruppen-ID und die roleTemplate-IDs sowie je Anwendung appId,
        resourceAppId, Berechtigungs-ID und Berechtigungstyp. Namen und governedTenantCanTerminate bleiben
        unberücksichtigt, da sie nicht in beiden Quellen vorliegen. Alles wird kleingeschrieben und sortiert.
        Die Signatur ersetzt den Versionsvergleich, wenn keine Version vorliegt.
    #>
    param(
        [AllowNull()]
        [object] $Policy
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $ordinal = [System.StringComparer]::Ordinal

    foreach ($assignment in @(Get-SafeArray -InputObject $Policy -Name 'delegatedAdministrationRoleAssignments')) {
        $group = Get-SafeProperty -InputObject $assignment -Name 'group'
        $groupId = ([string] (Get-SafeProperty -InputObject $group -Name 'id')).ToLowerInvariant()
        $roleIds = [System.Collections.Generic.List[string]]::new()

        foreach ($role in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $roleIds.Add(([string] (Get-SafeProperty -InputObject $role -Name 'id')).ToLowerInvariant())
        }

        $roleIds.Sort($ordinal)
        $lines.Add(('role|{0}|{1}' -f $groupId, ($roleIds -join ',')))
    }

    foreach ($application in @(Get-SafeArray -InputObject $Policy -Name 'multiTenantApplicationsToProvision')) {
        $appId = ([string] (Get-SafeProperty -InputObject $application -Name 'appId')).ToLowerInvariant()
        $permissions = [System.Collections.Generic.List[string]]::new()

        foreach ($resource in @(Get-SafeArray -InputObject $application -Name 'requiredResourceAccesses')) {
            $resourceAppId = ([string] (Get-SafeProperty -InputObject $resource -Name 'resourceAppId')).ToLowerInvariant()

            foreach ($permission in @(Get-SafeArray -InputObject $resource -Name 'permissions')) {
                $permissionId = ([string] (Get-SafeProperty -InputObject $permission -Name 'id')).ToLowerInvariant()
                $permissionType = ([string] (Get-SafeProperty -InputObject $permission -Name 'type')).ToLowerInvariant()
                $permissions.Add(('{0}/{1}/{2}' -f $resourceAppId, $permissionId, $permissionType))
            }
        }

        $permissions.Sort($ordinal)
        $lines.Add(('app|{0}|{1}' -f $appId, ($permissions -join ',')))
    }

    $lines.Sort($ordinal)

    return $lines -join [Environment]::NewLine
}

function Compare-RelationshipWithTemplate {
    <#
    .SYNOPSIS
        Vergleicht den Snapshot einer Beziehung mit dem Template, aus dem sie stammt: 'Current' oder 'Stale'.
    .DESCRIPTION
        Verglichen werden policySnapshot.version und die Version des Templates. Sind beide gleich, ist die
        Beziehung aktuell; jede Abweichung gilt als veraltet (neuer Handshake nötig). policySnapshot.version ist
        in Microsoft Learn nicht dokumentiert, in echten Antworten aber vorhanden. Fehlt eine der beiden
        Versionen oder ist sie keine Version, entscheidet die Signatur (Get-PolicySignature), damit eine
        fehlende Version nicht bei jedem Lauf als veraltet erscheint.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship,

        [Parameter(Mandatory)]
        [object] $Template
    )

    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $versionParameters = @{
        Left  = Get-SafeProperty -InputObject $snapshot -Name 'version'
        Right = Get-SafeProperty -InputObject $Template -Name 'version'
    }
    $comparison = Compare-GovernanceVersion @versionParameters

    if ($null -ne $comparison) {
        if ($comparison -eq 0) {
            return 'Current'
        }

        return 'Stale'
    }

    if ((Get-PolicySignature -Policy $snapshot) -eq (Get-PolicySignature -Policy $Template)) {
        return 'Current'
    }

    return 'Stale'
}

function Get-ReconciliationPlan {
    <#
    .SYNOPSIS
        Ordnet die Beziehungen eines Members den Templates seiner Tenant-Gruppe zu.
    .DESCRIPTION
        Jede Beziehung wird über policySnapshot.policyId einem Template zugeordnet; jedes Template soll genau eine
        Beziehung haben. Ergebnis:
          Current  Template und Beziehung mit gleicher Version.
          Stale    Beziehung vorhanden, aber der Snapshot ist veraltet (neuer Handshake nötig).
          Missing  Template ohne Beziehung (Request erzeugen).
          Orphans  Beziehung ohne Template der Gruppe. Wird nur gemeldet, nie automatisch terminiert.
          Skipped  nicht berücksichtigte Beziehungen (nicht aktiv, addOnTenant, Template 'default').
        -Templates sind die Templates der Tenant-Gruppe des Members, nicht alle Templates des Masters.
        Die Funktion ist für Phase 2 vorbereitet und in Phase 1 nicht eingebunden.
    #>
    param(
        [object[]] $Relationships = @(),

        [object[]] $Templates = @()
    )

    $managed = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[object]]::new()
    $stale = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[object]]::new()
    $orphans = [System.Collections.Generic.List[object]]::new()
    $templateIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($relationship in @($Relationships)) {
        if ($null -eq $relationship) {
            continue
        }

        if (Test-ManagedRelationship -Relationship $relationship) {
            $managed.Add($relationship)
        }
        else {
            $skipped.Add($relationship)
        }
    }

    foreach ($template in @($Templates)) {
        if ($null -ne $template) {
            [void] $templateIds.Add([string] (Get-SafeProperty -InputObject $template -Name 'id'))
        }
    }

    foreach ($relationship in $managed) {
        $snapshot = Get-SafeProperty -InputObject $relationship -Name 'policySnapshot'
        $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')

        if (-not $templateIds.Contains($policyId)) {
            $orphans.Add($relationship)
        }
    }

    foreach ($template in @($Templates)) {
        if ($null -eq $template) {
            continue
        }

        $templateId = [string] (Get-SafeProperty -InputObject $template -Name 'id')
        $matching = @(
            $managed | Where-Object {
                $snapshot = Get-SafeProperty -InputObject $_ -Name 'policySnapshot'
                [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId') -eq $templateId
            }
        )

        if ($matching.Count -eq 0) {
            $missing.Add($template)
            continue
        }

        $currentRelationship = $null

        foreach ($relationship in $matching) {
            $state = Compare-RelationshipWithTemplate -Relationship $relationship -Template $template

            if ($state -eq 'Current') {
                $currentRelationship = $relationship
                break
            }
        }

        if ($null -ne $currentRelationship) {
            $current.Add([pscustomobject]@{ Template = $template; Relationship = $currentRelationship })
        }
        else {
            $stale.Add([pscustomobject]@{ Template = $template; Relationship = $matching[0] })
        }
    }

    return [pscustomobject]@{
        Current = $current.ToArray()
        Stale   = $stale.ToArray()
        Missing = $missing.ToArray()
        Orphans = $orphans.ToArray()
        Skipped = $skipped.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Ablauf
# ---------------------------------------------------------------------------

function Get-GovernedTenantList {
    <#
    .SYNOPSIS
        Bildet die Member-Liste aus -GovernedTenantFqdn und/oder der Konfigurationsdatei.
    .DESCRIPTION
        Nur -GovernedTenantFqdn: genau diese Member. Nur -ConfigurationPath: alle tenantPrimaryDomain-Einträge
        der Gruppen tenantGroup* ohne Doppelte (Vergleich ohne Beachtung der Groß-/Kleinschreibung). Beides: die
        genannten Member, die alle in der Konfiguration stehen müssen, da die Konfiguration festlegt, welche
        Beziehungen bestehen. governanceTenantPrimaryDomain muss zum Master passen. Aufruf immer mit @(...).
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

    foreach ($fqdn in @($GovernedTenantFqdn)) {
        if (-not [string]::IsNullOrWhiteSpace($fqdn) -and $requestedSet.Add($fqdn.Trim())) {
            $requested.Add($fqdn.Trim())
        }
    }

    if ($ConfigurationPath) {
        $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
        $configuredMaster = [string] (Get-SafeProperty -InputObject $configuration -Name 'governanceTenantPrimaryDomain')

        if ($configuredMaster -ne $GoverningTenantFqdn) {
            throw "Die Konfiguration gehört zum Master '$configuredMaster', nicht zu '$GoverningTenantFqdn': $ConfigurationPath"
        }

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
        Stoppt mit einer klaren Meldung, wenn mehr Member angegeben sind, als ein Lauf bearbeitet.
    .DESCRIPTION
        Alle Tokens des Laufs bleiben bis zum Ende im Arbeitsspeicher der einen Engine (es wird nichts auf die
        Festplatte geschrieben), und ihre Gültigkeit ist begrenzt. Deshalb gilt ein Höchstwert je Lauf.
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

function New-MemberResult {
    <#
    .SYNOPSIS
        Erzeugt das Ergebnisobjekt je Member; die Standardansicht zeigt Member, Status, InvitationId und Duration.
    .DESCRIPTION
        Status: Invited (Einladung im Master bestätigt), Ready (Modus reconciliation, Anmeldung bestätigt), Failed
        oder Planned (nur -WhatIf). RoleUsed ist die Rolle, mit der der Member bearbeitet wurde; RoleActivated
        ist $true, wenn das Skript sie aktiviert hat (nicht, wenn sie schon aktiv war).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [string] $Mode = '',

        [Parameter(Mandatory)]
        [ValidateSet('Invited', 'Ready', 'Failed', 'Planned')]
        [string] $Status,

        [string] $InvitationId = '',

        [bool] $InvitationReused = $false,

        [string] $RoleUsed = '',

        [bool] $RoleActivated = $false,

        [timespan] $Duration = [timespan]::Zero,

        [string] $Message = ''
    )

    $result = [pscustomobject]@{
        Member           = $Member
        Status           = $Status
        Mode             = $Mode
        InvitationId     = $InvitationId
        InvitationReused = $InvitationReused
        RoleUsed         = $RoleUsed
        RoleActivated    = $RoleActivated
        Duration         = $Duration.ToString('hh\:mm\:ss')
        DurationSeconds  = [int] [Math]::Round($Duration.TotalSeconds)
        Message          = $Message
    }

    $displayProperties = [string[]] @('Member', 'Status', 'InvitationId', 'Duration')
    $displaySet = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $displayProperties)
    $standardMembers = [System.Management.Automation.PSMemberSet]::new(
        'PSStandardMembers',
        [System.Management.Automation.PSMemberInfo[]] @($displaySet)
    )
    $result.PSObject.Members.Add($standardMembers)

    return $result
}

function Get-MemberPreflightError {
    <#
    .SYNOPSIS
        Prüft ohne Aufruf, ob ein Member bearbeitet werden kann: Tenant-ID aufgelöst und nicht der Master.
    .OUTPUTS
        Die Fehlermeldung oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    if (-not $MemberTenantId) {
        return (
            "Die Tenant-ID zu '$MemberFqdn' konnte nicht ermittelt werden (FQDN prüfen oder " +
            'login.microsoftonline.com nicht erreichbar).'
        )
    }

    if ([string]::Equals($MemberTenantId, $MasterTenantId, [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'Der Member-Tenant entspricht dem Master-Tenant; ein Tenant kann sich nicht selbst verwalten.'
    }

    return $null
}

function Get-MemberPlan {
    <#
    .SYNOPSIS
        Bereitet einen Member vor (nur lesend): Tenant-ID prüfen und den Modus bestimmen.
    .DESCRIPTION
        Der Modus ist reconciliation, wenn zwischen Master und Member mindestens eine aktive Beziehung (status
        active) besteht, sonst onboarding. Die Existenzprüfung ist unabhängig vom Verwaltungsfilter
        Test-ManagedRelationship: addOnTenant, das Systemtemplate default und andere Status zählen nur für die
        Planung in Phase 2 nicht als verwaltet; eine aktive Beziehung verhindert die Einladung in jedem Fall. Eine
        Beziehung mit einem anderen Status als active (etwa terminationRequestedByGoverningTenant) gilt nicht als
        aktiv; dass dann eine neue Einladung folgt, ist eine Annahme, die live zu prüfen ist. Fehler werden nicht
        ausgelöst, sondern in der Eigenschaft Error zurückgegeben, damit der Stapel mit dem nächsten Member
        weiterläuft. Der Aufruf erfolgt innerhalb der Master-Sitzung.
    .PARAMETER MemberTenantId
        Aufgelöste Tenant-ID des Members; leer, wenn sie nicht ermittelt werden konnte.
    .OUTPUTS
        PSCustomObject mit MemberFqdn, MemberTenantId, Mode, MasterTenantName, ActiveCount, ManagedCount und Error.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    $plan = [pscustomobject]@{
        MemberFqdn       = $MemberFqdn
        MemberTenantId   = $null
        Mode             = $null
        MasterTenantName = $null
        ActiveCount      = 0
        ManagedCount     = 0
        Error            = $null
    }

    $preflightError = Get-MemberPreflightError -MemberFqdn $MemberFqdn -MemberTenantId $MemberTenantId -MasterTenantId $MasterTenantId

    if ($preflightError) {
        $plan.Error = $preflightError
        return $plan
    }

    $plan.MemberTenantId = $MemberTenantId

    try {
        $relationshipParameters = @{
            GovernedTenantId  = $MemberTenantId
            GoverningTenantId = $MasterTenantId
        }
        $allRelationships = @(Get-GovernanceRelationship @relationshipParameters)
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $plan.Error = (
            'Die Beziehungen konnten im Master nicht gelesen werden (Abfrage mit dem Master-Token; der ' +
            "Member-Tenant ist hier nur ein Filterwert, die Anmeldung am Member folgt erst danach): $failure"
        )
        return $plan
    }

    $activeRelationships = @(
        $allRelationships | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active'
        }
    )
    $plan.ActiveCount = $activeRelationships.Count
    $plan.ManagedCount = @($allRelationships | Where-Object { Test-ManagedRelationship -Relationship $_ }).Count

    if ($activeRelationships.Count -gt 0) {
        $plan.Mode = 'reconciliation'
        $plan.MasterTenantName = [string] (Get-SafeProperty -InputObject $activeRelationships[0] -Name 'governingTenantName')
    }
    else {
        $plan.Mode = 'onboarding'
    }

    return $plan
}

function Invoke-MemberPhase1 {
    <#
    .SYNOPSIS
        Phase 1 in der offenen Member-Sitzung: Anmeldung, Rolle, Einladung und Bestätigung im Master.
    .DESCRIPTION
        Der Aufruf gehört in Use-GovernanceSession mit der Member-Sitzung; sonst stoppt die Funktion, bevor etwas
        angemeldet oder gesendet wird. Ablauf:
          1. Anmeldung am Member (Connect-GovernanceTenant): Tenant, delegiertes Token und Scopes werden geprüft.
          2. Rolle bereitstellen (Initialize-GovernanceRole): eine aktive Rolle verwenden oder per PIM aktivieren,
             falls nötig zweite Anmeldung, Zugriff und Restlaufzeit prüfen. Unter -WhatIf wird eine nur berechtigte
             Rolle nicht aktiviert; der Member ist dann Planned.
          3. Modus reconciliation: keine Einladung; Status Ready.
          4. Modus onboarding: eine gültige vorhandene Einladung an den Master wiederverwenden, sonst im Member
             senden (unter -WhatIf nicht gesendet: Planned). Danach bestätigt der Master die Einladung über Graph
             (verschachtelte Master-Sitzung, Backoff für die Propagation). Ist sie nach -TimeoutSeconds nicht
             sichtbar, schlägt der Member fehl.
          5. Erweiterungspunkt für Phase 2 (nicht umgesetzt; siehe den markierten Kommentar im Code).
    .OUTPUTS
        PSCustomObject mit Status, InvitationId, InvitationReused und Message. Rolle und Dauer ergänzt
        Invoke-MemberWorkflow.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [ValidateRange(30, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession

    $memberFqdn = $MemberSession.TenantFqdn
    $masterFqdn = $MasterSession.TenantFqdn
    $mode = [string] $Plan.Mode

    $null = Connect-GovernanceTenant -Session $MemberSession

    $roleParameters = @{
        Session                  = $MemberSession
        DurationMinutes          = $RoleActivationDurationMinutes
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }
    $null = Initialize-GovernanceRole @roleParameters

    if ($MemberSession.RoleSkippedByWhatIf) {
        $next = if ($mode -eq 'onboarding') {
            'Danach würde die Einladung geprüft und bei Bedarf gesendet.'
        }
        else {
            'Danach würde die Anmeldung bestätigt.'
        }

        return [pscustomobject]@{
            Status           = 'Planned'
            InvitationId     = ''
            InvitationReused = $false
            Message          = (
                "WhatIf (Modus $mode): Die Rolle '$($MemberSession.RoleName)' ist berechtigt, aber nicht aktiv, " +
                "und würde für $RoleActivationDurationMinutes Minuten aktiviert. $next"
            )
        }
    }

    if ($mode -ne 'onboarding') {
        Write-Log -Message "${memberFqdn}: Anmeldung und Rolle bestätigt; im Modus reconciliation ist keine Einladung nötig."
        $outcome = [pscustomobject]@{
            Status           = 'Ready'
            InvitationId     = ''
            InvitationReused = $false
            Message          = 'Anmeldung und Rolle im Member bestätigt (keine Einladung nötig); die Annahme folgt in Phase 2.'
        }
    }
    else {
        $listParameters = @{
            GoverningTenantId = $MasterSession.TenantId
            GovernedTenantId  = $MemberSession.TenantId
            ValidOnly         = $true
        }
        $existing = @(Get-GovernanceInvitation @listParameters)
        $reused = $false

        if ($existing.Count -gt 0) {
            $invitation = $existing[0]
            $reused = $true
            Write-Log -Message "${memberFqdn}: Eine gültige Einladung an den Master besteht bereits und wird wiederverwendet: $($invitation.Id)"
        }
        else {
            if (-not $PSCmdlet.ShouldProcess($memberFqdn, "Governance-Einladung an den Master $masterFqdn senden")) {
                return [pscustomobject]@{
                    Status           = 'Planned'
                    InvitationId     = ''
                    InvitationReused = $false
                    Message          = (
                        'WhatIf (Modus onboarding): Es besteht keine gültige Einladung an den Master; ' +
                        'sie würde gesendet.'
                    )
                }
            }

            Write-Log -Message "${memberFqdn}: Sende die Governance-Einladung an den Master $masterFqdn."
            $invitation = New-GovernanceInvitation -GoverningTenantId $MasterSession.TenantId
        }

        # Maßgeblich ist, was der Master über Graph zeigt, nicht die Antwort des Members.
        $confirmParameters = @{
            MasterTenantId       = $MasterSession.TenantId
            MemberTenantId       = $MemberSession.TenantId
            ExpectedInvitationId = $invitation.Id
            TimeoutSeconds       = $TimeoutSeconds
        }
        $confirmed = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-GovernanceInvitation @confirmParameters
        }

        if ($null -eq $confirmed) {
            throw (
                "Propagation-Timeout: Die Einladung ist nach $TimeoutSeconds Sekunden im Master nicht sichtbar. " +
                'Es wird kein Request erzeugt.'
            )
        }

        $until = Format-UtcAndLocalTime -Utc $confirmed.ExpirationUtc
        Write-Log -Message "${memberFqdn}: Einladung $($confirmed.Id) im Master bestätigt (gültig bis $until, wiederverwendet: $reused)."
        $outcome = [pscustomobject]@{
            Status           = 'Invited'
            InvitationId     = $confirmed.Id
            InvitationReused = $reused
            Message          = 'Einladung im Master bestätigt; der Request folgt in Phase 2.'
        }
    }

    # =====================================================================================================
    # PHASE-2-ERWEITERUNGSPUNKT (nicht umgesetzt)
    # Hier folgt Phase 2 in derselben offenen Member-Sitzung, ohne zweite Anmeldung des Members:
    #   1. Master-Sitzung (Use-GovernanceSession -Session $MasterSession): den Governance Request mit dem Policy
    #      Template anlegen (POST governanceRequests).
    #   2. Member-Sitzung: die Requests des Members auflisten und den Request über policySnapshot.policyId dem
    #      Template zuordnen.
    #   3. Member-Sitzung: den Request per PATCH annehmen (status accepted).
    #   4. Master- und Member-Sitzung: wiederholt lesen, bis die Beziehung den Status active hat (Zeitlimit
    #      $TimeoutSeconds).
    # Bereits erfüllt: Rolle bereit, Zugriff geprüft und mindestens 15 Minuten Restlaufzeit (Member). Vor dem
    # nächsten Member prüft Invoke-MemberWorkflow die Restlaufzeit des Masters erneut.
    # =====================================================================================================

    return $outcome
}

function Invoke-MemberWorkflow {
    <#
    .SYNOPSIS
        Bearbeitet einen Member in einer eigenen Sitzung und liefert immer ein Ergebnisobjekt, auch bei Fehlern.
    .DESCRIPTION
        Prüft vor der Anmeldung die Restlaufzeit des Master-Tokens (mindestens 15 Minuten), legt die Member-Sitzung
        an und führt Invoke-MemberPhase1 innerhalb von Use-GovernanceSession aus. Die Member-Sitzung bleibt offen,
        bis dieser Member fertig oder gescheitert ist. Jeder Fehler, auch ein geöffneter Schutzschalter der Engine,
        macht nur diesen Member zu Failed; die Meldung steht im Ergebnis und im Log, und der Aufrufer macht mit dem
        nächsten Member weiter.
    .OUTPUTS
        Ergebnisobjekt von New-MemberResult.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [ValidateRange(30, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $memberFqdn = [string] $Plan.MemberFqdn
    $mode = [string] $Plan.Mode
    $memberSession = $null

    try {
        try {
            $null = Assert-SessionLifetime -Session $MasterSession
        }
        catch {
            throw (
                "$($_.Exception.Message) Dieser Member wurde nicht bearbeitet; die noch offenen Member bitte in " +
                'einem neuen Lauf starten.'
            )
        }

        $sessionParameters = @{
            Kind              = 'Member'
            Engine            = $Engine
            TenantFqdn        = $memberFqdn
            TenantId          = $Plan.MemberTenantId
            RequiredScopes    = $script:MemberRequiredScopes
            ForbiddenTenantId = $MasterSession.TenantId
        }
        $memberSession = New-GovernanceSession @sessionParameters

        $phaseParameters = @{
            MemberSession                 = $memberSession
            MasterSession                 = $MasterSession
            Plan                          = $Plan
            RoleActivationDurationMinutes = $RoleActivationDurationMinutes
            RoleActivationJustification   = $RoleActivationJustification
            RoleActivationTicketNumber    = $RoleActivationTicketNumber
            RoleActivationTicketSystem    = $RoleActivationTicketSystem
            TimeoutSeconds                = $TimeoutSeconds
        }
        $outcome = Use-GovernanceSession -Session $memberSession -ScriptBlock {
            Invoke-MemberPhase1 @phaseParameters
        }

        $resultParameters = @{
            Member           = $memberFqdn
            Mode             = $mode
            Status           = $outcome.Status
            InvitationId     = $outcome.InvitationId
            InvitationReused = $outcome.InvitationReused
            RoleUsed         = $memberSession.RoleName
            RoleActivated    = $memberSession.RoleActivated
            Duration         = $stopwatch.Elapsed
            Message          = $outcome.Message
        }

        return New-MemberResult @resultParameters
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
        Write-Log -Level WARN -Message "${memberFqdn}: $failure"

        $failedParameters = @{
            Member        = $memberFqdn
            Mode          = $mode
            Status        = 'Failed'
            RoleUsed      = if ($null -ne $memberSession) { $memberSession.RoleName } else { '' }
            RoleActivated = if ($null -ne $memberSession) { [bool] $memberSession.RoleActivated } else { $false }
            Duration      = $stopwatch.Elapsed
            Message       = $failure
        }

        return New-MemberResult @failedParameters
    }
}

function Initialize-MasterPhase {
    <#
    .SYNOPSIS
        Master-Phase: Anmeldung, Rolle, Modus aller Member (nur lesend) und die Einstellung für Einladungen.
    .DESCRIPTION
        Alles läuft in der Master-Sitzung. Jeder Fehler bricht den Lauf vor dem ersten Member ab; die Funktion löst
        dann eine Ausnahme aus. Ablauf: am Master anmelden (Tenant, delegiertes Token, Scopes), die Rolle
        bereitstellen (Initialize-GovernanceRole), je Member den Modus bestimmen (Get-MemberPlan) und, wenn
        mindestens ein Member im Modus onboarding ist, die Einstellung canReceiveInvitations lesen
        (Assert-InvitationsEnabled). Die lesenden Schritte laufen für alle Member vor der ersten Anmeldung eines
        Members, damit eine fehlende Rolle oder eine deaktivierte Einstellung sofort auffallen. Ist unter -WhatIf
        die Master-Rolle nur berechtigt, wird sie nicht aktiviert; ohne sie ist der Master nicht lesbar, und
        WhatIfSkipped ist gesetzt.
    .PARAMETER Member
        Einträge mit Fqdn und TenantId (leer, wenn die Tenant-ID nicht aufgelöst werden konnte).
    .OUTPUTS
        PSCustomObject mit Session (Master-Sitzung), Plans (je Member ein Ergebnis von Get-MemberPlan) und
        WhatIfSkipped.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [object[]] $Member,

        [ValidateRange(30, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $sessionParameters = @{
        Kind           = 'Master'
        Engine         = $Engine
        TenantFqdn     = $GoverningTenantFqdn
        TenantId       = $MasterTenantId
        RequiredScopes = $script:MasterRequiredScopes
    }
    $masterSession = New-GovernanceSession @sessionParameters
    $plans = [System.Collections.Generic.List[object]]::new()
    $roleParameters = @{
        Session                  = $masterSession
        DurationMinutes          = $RoleActivationDurationMinutes
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    $null = Use-GovernanceSession -Session $masterSession -ScriptBlock {
        $null = Connect-GovernanceTenant -Session $masterSession
        $null = Initialize-GovernanceRole @roleParameters

        if ($masterSession.RoleSkippedByWhatIf) {
            return
        }

        foreach ($entry in $Member) {
            $planParameters = @{
                MemberFqdn     = [string] $entry.Fqdn
                MemberTenantId = [string] $entry.TenantId
                MasterTenantId = $masterSession.TenantId
            }
            $plan = Get-MemberPlan @planParameters

            if ($plan.Error) {
                Write-Log -Level WARN -Message "$($entry.Fqdn): $($plan.Error)"
            }
            else {
                Write-Log -Message "$($entry.Fqdn): Tenant-ID $($plan.MemberTenantId), Modus $($plan.Mode)."
            }

            $plans.Add($plan)
        }

        $onboarding = @($plans | Where-Object { -not $_.Error -and $_.Mode -eq 'onboarding' })

        if ($onboarding.Count -gt 0) {
            Assert-InvitationsEnabled
            Write-Log -Message 'Einladungen sind im Master aktiviert (canReceiveInvitations = true).'
        }
    }

    return [pscustomobject]@{
        Session       = $masterSession
        Plans         = $plans.ToArray()
        WhatIfSkipped = [bool] $masterSession.RoleSkippedByWhatIf
    }
}

function Invoke-HandshakeBatch {
    <#
    .SYNOPSIS
        Führt Phase 1 für alle Member in einem Lauf aus und liefert je Member ein Ergebnisobjekt.
    .DESCRIPTION
        Ablauf: höchstens 20 Member und gültige Tenant-Bezeichner prüfen; die Tenant-IDs auflösen (Master zuerst);
        die Engine starten (im finally-Block gestoppt und freigegeben); die Master-Phase ausführen
        (Initialize-MasterPhase); danach die Member nacheinander (Invoke-MemberWorkflow). Ein Fehler in der
        Master-Phase bricht den Lauf vor dem ersten Member mit einer Ausnahme ab. Ein Fehler bei einem Member macht
        nur diesen Member zu Failed; der Stapel läuft weiter.

        Unter -WhatIf erfolgen nur Anmeldungen und lesende Aufrufe. Eine nur berechtigte Rolle wird nicht
        aktiviert (Status Planned), und es wird keine Einladung gesendet. Eine vorhandene gültige Einladung wird
        bestätigt (Status Invited), ein Member im Modus reconciliation bleibt Ready. Ist die Master-Rolle nur
        berechtigt, sind Modus und Einladungseinstellung nicht lesbar: Alle Member sind dann Planned, und kein
        Member wird angemeldet.
    .OUTPUTS
        Je Member ein Ergebnisobjekt von New-MemberResult, in der Reihenfolge der Member.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]] $GovernedTenantFqdn,

        [ValidateRange(30, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [ValidateRange(1, 240)]
        [int] $TimeoutMinutes = 10
    )

    Assert-MemberLimit -Member $GovernedTenantFqdn

    foreach ($identifier in (@($GoverningTenantFqdn) + @($GovernedTenantFqdn))) {
        if (-not (Test-TenantIdentifier -Value $identifier)) {
            throw "Ungültiger Tenant-Bezeichner '$identifier'; erwartet wird ein FQDN oder eine Tenant-GUID."
        }
    }

    $timeoutSeconds = $TimeoutMinutes * 60
    Write-Log -Message "Governance-Handshake Phase 1: Master $GoverningTenantFqdn, $(@($GovernedTenantFqdn).Count) Member."

    $masterTenantId = Resolve-GovernanceTenantId -Tenant $GoverningTenantFqdn

    if (-not $masterTenantId) {
        throw (
            "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
            '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
        )
    }

    Write-Log -Message "Master ${GoverningTenantFqdn}: Tenant-ID $masterTenantId."

    $members = @(
        foreach ($fqdn in $GovernedTenantFqdn) {
            [pscustomobject]@{
                Fqdn     = $fqdn
                TenantId = [string] (Resolve-GovernanceTenantId -Tenant $fqdn)
            }
        }
    )

    $roleOptions = @{
        RoleActivationDurationMinutes = $RoleActivationDurationMinutes
        RoleActivationJustification   = $RoleActivationJustification
        RoleActivationTicketNumber    = $RoleActivationTicketNumber
        RoleActivationTicketSystem    = $RoleActivationTicketSystem
        TimeoutSeconds                = $timeoutSeconds
    }
    $results = [System.Collections.Generic.List[object]]::new()
    $engine = $null

    try {
        $engine = New-GovernanceEngine
        Write-Log -Message 'AzureApiEngine gestartet (eine Engine für alle Tenants; Tokens nur im Arbeitsspeicher).'

        try {
            $masterParameters = @{
                Engine              = $engine
                GoverningTenantFqdn = $GoverningTenantFqdn
                MasterTenantId      = $masterTenantId
                Member              = $members
            }
            $masterPhase = Initialize-MasterPhase @masterParameters @roleOptions
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: $failure"

            throw "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': $failure"
        }

        if ($masterPhase.WhatIfSkipped) {
            Write-Log -Message (
                'WhatIf: Ohne die Master-Rolle sind Modus und Einladungseinstellung nicht lesbar; ' +
                'die Member werden nicht angemeldet.'
            )

            foreach ($entry in $members) {
                $preflightParameters = @{
                    MemberFqdn     = $entry.Fqdn
                    MemberTenantId = $entry.TenantId
                    MasterTenantId = $masterTenantId
                }
                $preflightError = Get-MemberPreflightError @preflightParameters

                if ($preflightError) {
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $preflightError))
                    continue
                }

                $plannedMessage = (
                    "WhatIf: Die Rolle '$($masterPhase.Session.RoleName)' im Master ist berechtigt, aber nicht " +
                    'aktiv, und würde aktiviert. Ohne sie sind Modus und Einladungseinstellung nicht lesbar; ' +
                    'der Member wird deshalb nicht angemeldet.'
                )
                $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Planned' -Message $plannedMessage))
            }
        }
        else {
            $total = @($masterPhase.Plans).Count
            $index = 0

            foreach ($plan in $masterPhase.Plans) {
                $index++

                if ($plan.Error) {
                    $results.Add((New-MemberResult -Member $plan.MemberFqdn -Mode ([string] $plan.Mode) -Status 'Failed' -Message $plan.Error))
                    continue
                }

                Write-Log -Message "Member $index von ${total}: $($plan.MemberFqdn) (Modus $($plan.Mode))."

                try {
                    $workflowParameters = @{
                        Plan          = $plan
                        MasterSession = $masterPhase.Session
                        Engine        = $engine
                    }
                    $results.Add((Invoke-MemberWorkflow @workflowParameters @roleOptions))
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
                    Write-Log -Level WARN -Message "$($plan.MemberFqdn): $failure"
                    $results.Add((New-MemberResult -Member $plan.MemberFqdn -Mode ([string] $plan.Mode) -Status 'Failed' -Message $failure))
                }
            }
        }
    }
    finally {
        Stop-GovernanceEngine -Engine $engine
    }

    $summary = @(
        $results | Group-Object -Property Status | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }
    ) -join ', '
    Write-Log -Message "Phase 1 abgeschlossen: $summary. Phase 2 (Request und Annahme) ist nicht umgesetzt."

    if ($WhatIfPreference) {
        Write-Log -Message 'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt; keine Rolle aktiviert, keine Einladung gesendet.'
    }

    foreach ($failed in @($results | Where-Object { $_.Status -eq 'Failed' })) {
        Write-Log -Level WARN -Message "Fehlgeschlagen: $($failed.Member): $($failed.Message)"
    }

    return $results.ToArray()
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

# Beim Dot-Sourcing (etwa für Tests) werden nur die Funktionen bereitgestellt.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-LogFile -RequestedPath $LogPath

$memberListParameters = @{
    GovernedTenantFqdn  = $GovernedTenantFqdn
    ConfigurationPath   = $ConfigurationPath
    GoverningTenantFqdn = $GoverningTenantFqdn
}
$members = @(Get-GovernedTenantList @memberListParameters)
Assert-MemberLimit -Member $members

Import-GovernanceEngine -Path $EngineModulePath

$batchParameters = @{
    GoverningTenantFqdn           = $GoverningTenantFqdn
    GovernedTenantFqdn            = $members
    RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    RoleActivationJustification   = $RoleActivationJustification
    RoleActivationTicketNumber    = $RoleActivationTicketNumber
    RoleActivationTicketSystem    = $RoleActivationTicketSystem
    TimeoutMinutes                = $TimeoutMinutes
}
$handshakeResults = @(Invoke-HandshakeBatch @batchParameters)
$handshakeResults

if (@($handshakeResults | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) {
    exit 1
}
