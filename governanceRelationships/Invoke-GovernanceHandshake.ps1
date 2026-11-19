#Requires -Version 7.2
#Requires -Modules Microsoft.Graph.Authentication

<#
.SYNOPSIS
    Phase 1 des Governance-Handshakes: Der Member (Governed Tenant) sendet eine Governance-Einladung an den
    Master (Governing Tenant).

.DESCRIPTION
    Der Handshake zwischen Master (Governing Tenant) und Member (Governed Tenant) besteht aus drei Schritten:
      1. Der Member sendet eine Governance-Einladung an den Master.
      2. Der Master antwortet mit einem Governance Request, der ein Policy Template trägt.
      3. Der Member nimmt den Request an; danach besteht die Governance-Beziehung.

    Dieses Skript setzt Phase 1 um und endet vor dem Erzeugen des Governance Requests. Phase 2 (Request des
    Masters, Annahme durch den Member, Abgleich der Beziehungen) ist nicht umgesetzt.

    Das Master-Terminal (dieses Fenster) beginnt mit einer Anmeldung am Master und bedient alle Member nacheinander.
    Je Member öffnet das Master-Terminal einen eigenen Member-Prozess mit eigenem Anmeldekontext. Beide Prozesse
    halten ihren Anmeldekontext nur im Speicher (ContextScope 'Process') und tauschen über JSON-Dateien in einem
    Laufordner betriebliche Parameter und Status aus, jedoch niemals Tokens, Passwörter,
    App-/Client-Secrets oder private Schlüssel.

    Ablauf im Master-Terminal:
      1. Parameter prüfen und Member-Liste bilden.
      2. Anmeldung am Master; Kontext prüfen (Tenant-GUID, delegiert, Scopes vollständig).
      3. Rolle 'Tenant Governance Administrator' prüfen (im Master wird ersatzweise auch 'Tenant Governance
         Relationship Administrator' akzeptiert) und bei vorhandener PIM-Berechtigung automatisch aktivieren
         (selfActivate). Ist die Rolle weder aktiv noch in PIM aktivierbar, bricht das Skript mit einem Fehler ab.
         Anschließend wird geprüft, ob das Zugriffstoken die Rolle im Claim wids enthält. Ein Token, das
         nachweislich vor der Rolle ausgestellt wurde (unabhängig davon, ob dieses Skript, ein früherer Lauf oder das
         Portal die Rolle aktiviert hat), enthält sie nicht. Das Skript versucht dann genau eine Browser-Neuanmeldung
         mit temporär deaktiviertem WAM und stellt die ursprüngliche Einstellung in finally wieder her. Mit
         -UseDeviceCode wird stattdessen einmalig per Gerätecode neu angemeldet. Bleibt das Token alt, stoppt das
         Skript vor Tenant-Governance-Aufrufen mit fresh-token-required.
      4. Je Member Tenant-ID auflösen und den Modus bestimmen:
         onboarding     Es besteht nach aktueller Implementierung keine aktive Beziehung, die den Filter
                        Test-ManagedRelationship besteht. Der Member sendet eine Einladung.
         reconciliation Es besteht bereits eine aktive Beziehung. Keine Einladung nötig; das Member-Terminal
                        meldet nach Anmeldung und Rollenaktivierung die Bereitschaft für die spätere Annahme
                        (Phase 2).
         Vor Phase 2 ist noch zu trennen, ob überhaupt eine aktive Beziehung besteht, oder ob sie in den
         verwalteten Abgleichsumfang fällt. Eine ausgefilterte Beziehung darf nicht als fehlendes Onboarding gelten.
      5. Nur bei Modus onboarding: Einstellung canReceiveInvitations des Masters prüfen. Ist sie aus, bricht
         das Skript vor dem ersten Member-Terminal ab.
      6. Je Member: Laufordner anlegen, Member-Terminal starten, auf den Status warten, die Einladung in
         Microsoft Graph bestätigen (nicht der Datei vertrauen), Laufordner löschen.

    Ablauf im Member-Terminal:
      1. master-context.json lesen und die runId prüfen.
      2. Anmeldung am Member-Tenant; Kontext prüfen, der Tenant darf nicht der Master sein.
      3. Rolle 'Tenant Governance Administrator' prüfen und, falls noch nicht aktiv, über PIM automatisch
         aktivieren. Fehlt sowohl eine aktive als auch eine aktivierbare Zuweisung, meldet das Member-Terminal
         einen Fehler an den Master. Danach wird wie im Master der Claim wids des Tokens geprüft; ein nachweislich
         zu altes Token führt nach dem brokerfreien Erneuerungsversuch zum Status fresh-token-required. Das
         Member-Terminal übernimmt -UseDeviceCode aus master-context.json.
      4. Modus onboarding: vorhandene gültige Einladung an den Master wiederverwenden, sonst eine neue senden.
      5. Status in member-status.json schreiben, Fenster offen lassen (Phase 2 ist nicht umgesetzt).

.PARAMETER GoverningTenantFqdn
    Pflicht. FQDN (oder Tenant-GUID) des Masters, an dem die Anmeldung erfolgt.

.PARAMETER GovernedTenantFqdn
    Ein oder mehrere Member-Tenants (FQDN oder Tenant-GUID). Pflicht, wenn -ConfigurationPath fehlt. Zusammen
    mit -ConfigurationPath wählt der Parameter Member aus der Konfiguration aus.

.PARAMETER ConfigurationPath
    Optional. Pfad der governanceRelationships.json des Masters. Alle tenantPrimaryDomain-Einträge der
    Gruppen tenantGroup* (ohne Doppelte) sind dann die Member. governanceTenantPrimaryDomain muss zu
    -GoverningTenantFqdn passen. Eine Zuordnung der Gruppen zu Template-Präfixen erfolgt in Phase 1 nicht.

.PARAMETER UseDeviceCode
    Optional. Meldet im Master und in jedem Member-Terminal per Gerätecode an (Connect-MgGraph -UseDeviceCode)
    statt über den Windows-Anmeldebroker (WAM). Die Anmeldung umgeht den Token-Cache des Brokers und liefert immer
    ein neues Token, das die zum Zeitpunkt der Anmeldung aktiven Rollen im Claim wids enthält. Das ist die Abhilfe,
    wenn der Broker ein vor der Rollenaktivierung ausgestelltes Token zurückliefert. Der Browser zeigt den Code;
    das Konto wird dort gewählt. Ist das erste Token älter als die aktive Rolle, meldet das Skript einmalig erneut
    per Gerätecode an und verlangt dabei dasselbe Konto wie bei der ersten Anmeldung, damit das neue Token die Rolle
    enthält. Ohne den Schalter wird bei jedem nachweislich zu alten Token ein temporärer WAM-Aus-Versuch verwendet.
    In Tenants, in denen Conditional Access den Gerätecode-Flow sperrt (häufig in produktiven Umgebungen), ist der
    Schalter nicht nutzbar.

.PARAMETER RoleActivationDurationMinutes
    Optional (Standard 60, Bereich 15 bis 1440). Aktivierungsdauer in Minuten, wenn die Rolle 'Tenant Governance
    Administrator' über PIM aktiviert wird. Die angeforderte Dauer muss durch die ExpirationRule des jeweiligen
    Tenants erlaubt sein.

.PARAMETER RoleActivationJustification
    Optional. Begründungstext für die automatische PIM-Aktivierung (Pflichtfeld bei aktivierter
    Justification-Regel in der PIM-Richtlinie).

.PARAMETER RoleActivationTicketNumber
    Optional. Ticketnummer für die PIM-Aktivierung, falls die PIM-Richtlinie eines Tenants Ticketing verlangt.

.PARAMETER RoleActivationTicketSystem
    Optional. Ticketsystem für die PIM-Aktivierung, falls die PIM-Richtlinie eines Tenants Ticketing verlangt.

.PARAMETER TimeoutMinutes
    Optional (Standard 10). Wartezeit je Wartevorgang in Minuten: auf die Meldung des Member-Terminals und auf
    die Sichtbarkeit der Einladung im Master.

.PARAMETER LogPath
    Optional. Pfad einer Logdatei (UTF-8, wird fortgeschrieben); das Verzeichnis muss existieren. Das
    Member-Terminal schreibt in dieselbe Datei. Ohne Angabe erfolgt nur die Konsolenausgabe.

.PARAMETER Diagnostic
    Aktiviert strukturierte Diagnoseausgaben mit UTC-Zeitstempel, Phase und Prozess-ID. -Verbose aktiviert
    dieselbe Diagnose. Pro Member bleibt der Laufordner erhalten und enthält member-transcript.txt. Access-Token
    und Bearer-Header werden niemals ausgegeben; nur ausgewählte Claims. Diagnoseordner und Logs können
    Konto-, Tenant-, Einladungs- und PIM-Ticketdaten enthalten.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = '6hys28.onmicrosoft.com'
        GovernedTenantFqdn  = 'm365x61557987.onmicrosoft.com'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Ein Member: Anmeldung am Master, dann Member-Terminal, Einladung und Bestätigung im Master.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'master001.onmicrosoft.com'
        GovernedTenantFqdn  = 'member001.onmicrosoft.com'
        UseDeviceCode       = $true
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Wie das erste Beispiel, aber mit Gerätecode-Anmeldung: immer ein neues Token am Windows-Broker vorbei, auch
    wenn das Skript eine PIM-Rolle erst selbst aktiviert.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
        ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf

    Alle Member der Konfiguration. Mit -WhatIf erfolgen nur die Master-Anmeldung und lesende Aufrufe; es wird
    kein Member-Terminal gestartet und kein Laufordner angelegt.

.INPUTS
    Keine Pipeline-Eingabe.

.OUTPUTS
    Je Member ein Objekt mit Member, Status (Invited, Ready, FreshTokenRequired, Failed, Planned), InvitationId und Duration
    (Standardansicht als Tabelle). Weitere Eigenschaften: Mode, InvitationReused, DurationSeconds, Message.
    Fehler vor dem ersten Member beenden das Skript mit einer Ausnahme.

.NOTES
    Voraussetzungen:
      - PowerShell 7.2 oder neuer und das Modul Microsoft.Graph.Authentication.
      - Die angeforderten TenantGovernance- und PIM-Berechtigungen müssen je Tenant vor dem ersten Lauf mit
        Administratoreinwilligung genehmigt sein. Eine nur aktivierbare Rolle erteilt diese Einwilligung nicht.
      - Aktive oder in PIM aktivierbare (eligible) Rolle 'Tenant Governance Administrator' im Master und im
        jeweiligen Member (direkt oder über eine rollenzuweisbare Gruppe wie GOV-PIE-*). Ist die Rolle beim
        Anmelden noch nicht aktiv, aktiviert das Skript sie automatisch per PIM (selfActivate). Im Master wird
        ersatzweise auch 'Tenant Governance Relationship Administrator' akzeptiert. Ist keine passende Rolle
        aktiv oder aktivierbar, bricht der Vorgang mit einem Fehler ab.
      - Im Master müssen Einladungen aktiviert sein (canReceiveInvitations = true, Standard: aus). Das Skript
        liest die Einstellung nur.

    Berechtigungen (delegiert; keine App-Registrierung, kein Secret):
      Master  TenantGovernance-Setting.Read.All, TenantGovernance-Invitation.Read.All,
              TenantGovernance-Relationship.Read.All, TenantGovernance-Request.ReadWrite.All,
              TenantGovernance-PolicyTemplate.Read.All, RoleEligibilitySchedule.Read.Directory,
              RoleAssignmentSchedule.ReadWrite.Directory, User.Read
      Member  TenantGovernance-Invitation.ReadWrite.All, TenantGovernance-Request.ReadWrite.All,
              RoleEligibilitySchedule.Read.Directory, RoleAssignmentSchedule.ReadWrite.Directory, User.Read
              (TenantGovernance-Request.ReadWrite.All ist für die Annahme in Phase 2 vorgesehen. Ob die
              Sitzung bis dahin erhalten bleibt, ist das Architekturziel und nicht für jede Broker-/MFA-Situation
              garantiert).

    API-Versionen:
      Alle Aufrufe nutzen ausschließlich Microsoft Graph v1.0 (einschließlich der PIM-Endpunkte
      roleAssignmentScheduleInstances/filterByCurrentUser, roleEligibilityScheduleInstances/filterByCurrentUser
      und roleAssignmentScheduleRequests). Es werden keine Beta-Endpunkte verwendet.

    Laufzustand (JSON-Dateien, nie Tokens, nie im Repository):
      Ordner $env:LOCALAPPDATA\GovernanceHandshake\<RunId>, je Member eine neue RunId. Ohne -Diagnostic/-Verbose
      wird der Ordner im finally-Block gelöscht. In der Diagnose bleibt er erhalten; im Member enthält er
      zusätzlich member-transcript.txt. Dateien werden atomar geschrieben (Temp-Datei, dann Move), UTF-8 ohne
      BOM. Dateien mit abweichender runId werden ignoriert.
        master-context.json  Master an Member: runId, createdUtc, masterTenantId, masterTenantFqdn,
                             masterTenantName, governedTenantFqdn, governedTenantId, mode,
                             roleActivationDurationMinutes, roleActivationJustification,
                             roleActivationTicketNumber, roleActivationTicketSystem, useDeviceCode
        member-status.json   Member an Master: runId, updatedUtc, status (started, invited,
                             fresh-token-required, failed),
                             memberTenantId, memberTenantName, roleActivated, invitationId, expirationDateTime,
                             invitationReused, error
      Im Reconciliation-Modus dient started aktuell als Bereitschaftssignal; ein expliziter ready-Status ist noch
      nicht implementiert. Die dauerhafte Konfiguration (governanceRelationships.json) wird nur gelesen.
      Beziehungs-IDs werden nicht gespeichert, sondern zur Laufzeit aus Graph ermittelt; ihr Lebenszyklus bei
      Updates ist noch nicht live geprüft.

    Grenzen:
      - Phase 2 (Request, Annahme, Abgleich, Terminierung) ist nicht umgesetzt. Die Abgleichsfunktionen
        (Get-ReconciliationPlan und Hilfsfunktionen) sind vorhanden, aber nicht eingebunden. Verwaiste
        Beziehungen werden nur gemeldet, nie terminiert.
      - Die automatische PIM-Aktivierung unterstützt direkte und gruppenbasierte Entra-Rollenberechtigungen
        (unifiedRoleAssignmentScheduleRequest, selfActivate). Erfordert die PIM-Richtlinie eine menschliche
        Genehmigung (PendingApproval) oder einen zusätzlichen Conditional-Access-Authentifizierungskontext,
        bricht das Skript mit einem entsprechenden Hinweis ab. Eine automatische Deaktivierung beim Beenden
        erfolgt nicht (Entra PIM sperrt selfDeactivate in den ersten fünf Minuten nach der Aktivierung).
      - In Phase 1 warten die Member-Fenster nach dem Ende der Graph-Sitzung nur noch auf die Eingabetaste.
      - Retry-After wird nicht ausgewertet; die Wartezeiten sind fest.
      - Interaktive Anmeldung mit je einem Konto je Member. Eine unbeaufsichtigte Ausführung gibt es nicht.
      - Rollen stehen im Token-Claim wids und werden nur bei der Ausstellung übernommen. Zeigt PIM die Rolle als
        aktiv, das Token enthält sie aber nicht, antwortet der Tenant-Governance-Dienst mit HTTP 403 ('Insufficient
        directory role'). Das Skript liest wids lokal (ein zusätzlicher GET /me; kein Tokenwert wird ausgegeben)
        und vergleicht iat mit dem Beginn der Rolle. Ein nachweislich vor der Rolle ausgestelltes Token (unabhängig
        davon, wer die Rolle aktiviert hat) löst genau einen brokerfreien Erneuerungsversuch aus und führt bei
        weiterhin altem Token zum Abbruch mit fresh-token-required. Fehlt die Rolle ohne diesen Nachweis (etwa bei
        einer Zuweisung über eine Gruppe, deren Beginn nicht dem Zeitpunkt der Aktivierung entspricht), wird nur
        gewarnt, und die Antwort des Dienstes entscheidet.
      - WAM kann dasselbe, bis etwa 24 Stunden gültige Token zurückliefern. Bei einem nachweislich älteren Token
        wird deshalb ein temporärer WAM-Aus-Versuch unternommen, wenn der installierte Set-MgGraphOption-Befehl eine
        unterstützte Option und lesbare Rückgabe bietet. Der ursprüngliche persistente Wert wird in finally
        wiederhergestellt. Ein gesetzter Optionswert allein gilt nicht als Beweis; nur ein neues Token mit Rolle in
        wids zählt. Ob die Standard-ClientId WAM tatsächlich umgeht oder ein anderer Cache greift, bleibt live zu
        prüfen. Gerätecode bleibt explizit.
      - Eine abgebrochene oder durch ausstehende Administratoreinwilligung blockierte Anmeldung liefert eine
        gezielte Meldung mit dem ursprünglichen SDK-Fehler. Ein Graph-Token wurde dann nicht erzeugt.
      - Diagnoseausgaben protokollieren nur tid, upn, appid, scp, wids, amr, iat und exp aus dem Token. Die lokale
        Claims-Auswertung ist optional und bricht den Handshake bei fehlender SDK-Unterstützung nicht ab.

    Sicherheit:
      - Weder Tokens noch Geheimnisse werden gespeichert oder protokolliert; -SignOutFromBroker wird nie
        verwendet.
      - Außer Microsoft Graph wird nur der öffentliche Metadatenendpunkt von login.microsoftonline.com
        abgefragt (FQDN zu Tenant-ID, ohne Anmeldedaten).
      - Logdatei, Laufordner und Member-Transkript enthalten Tenant-FQDNs, Tenant-IDs, Einladungs-IDs,
        angemeldete Konten und ggf. PIM-Ticketangaben, aber niemals Tokenwerte oder Bearer-Header.
      - Die Gerätecode-Anmeldung zeigt einen kurzlebigen Code im Fenster. Er wird nicht in die Logdatei geschrieben,
        kann aber im Member-Transkript (-Diagnostic) stehen; er ist kein Token und nach wenigen Minuten wertlos.

    Live beobachtet (Lab, Windows, SDK 2.41.1):
      - OutputType HttpResponseMessage stellt den Authorization-Header bereit; die Claim-Prüfung funktioniert.
      - Der Windows-Broker lieferte über mehrere Läufe und drei PIM-Aktivierungen hinweg dasselbe, etwa 24 Stunden
        gültige Token, ausgestellt vor der ersten Aktivierung; wids enthielt die Rolle nicht, und der
        Tenant-Governance-Dienst antwortete mit HTTP 403 ('Insufficient directory role').
      - Eine vom Skript ausgelöste erneute Anmeldung über den Broker öffnet ein weiteres Fenster; deren Abbruch
        durch den Benutzer beendete den Lauf. Der Standardpfad versucht bei jedem nachweislich zu alten Token genau
        einen temporären WAM-Aus-Browserlauf und stellt die Einstellung wieder her.
      - Zwei aufeinanderfolgende Läufe erhielten dasselbe Token (ausgestellt 14:26 UTC, Ablauf am Folgetag 14:31 UTC),
        obwohl die Rolle ab 14:31 UTC aktiv war. Ein einfacher rerun ist daher keine Token-Erneuerung.

    Nicht live geprüft (Annahmen):
      - Ein Request ohne vorherige Einladung.
      - Ein Lauf mit -UseDeviceCode: Erwartet werden ein neues Token mit der Rolle in wids, erfolgreiche
        Tenant-Governance-Aufrufe und, bei einer Aktivierung durch das Skript, die einmalige erneute Anmeldung per
        Gerätecode. Ob Conditional Access den Gerätecode-Flow in den Tenants zulässt, ist offen.
      - Dass Disconnect-MgGraph -SignOutFromBroker im installierten SDK keine Konten entfernt (aus Quelltext und
        DLLs abgeleitet).
      - Ob Rollen aus einer Gruppenzuweisung (GOV-PIE-*) in wids stehen und welchen Beginn die Rolleninstanz dann
        hat; davon hängt ab, ob ein altes Token nachweisbar ist oder nur gewarnt wird.
      - Vollständiger Handshake nach Genehmigung der Administratoreinwilligung, insbesondere in den Member-Tenants.
        Im Master wurden Consent, PIM-Aktivierung und HTTP 403 bereits beobachtet.
      - Ob das installierte SDK WAM mit der Standard-ClientId trotz DisableLoginByWAM tatsächlich umgeht. Der
        Scriptpfad verlangt dafür ein neues Token mit Rolle; die Option allein ist kein Beweis.
      - Das Feld policySnapshot.version (in Microsoft Learn nicht dokumentiert).
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Master')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Master')]
    [ValidateNotNullOrEmpty()]
    [string] $GoverningTenantFqdn,

    [Parameter(ParameterSetName = 'Master')]
    [ValidateNotNullOrEmpty()]
    [string[]] $GovernedTenantFqdn,

    [Parameter(ParameterSetName = 'Master')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ConfigurationPath,

    [Parameter(ParameterSetName = 'Master')]
    [switch] $UseDeviceCode,

    [Parameter(ParameterSetName = 'Master')]
    [ValidateRange(15, 1440)]
    [int] $RoleActivationDurationMinutes = 60,

    [Parameter(ParameterSetName = 'Master')]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)',

    [Parameter(ParameterSetName = 'Master')]
    [string] $RoleActivationTicketNumber = '',

    [Parameter(ParameterSetName = 'Master')]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = '',

    [Parameter()]
    [switch] $Diagnostic,

    [Parameter(DontShow)]
    [ValidateSet('Master', 'Member')]
    [string] $Phase = 'Master',

    [Parameter(Mandatory, ParameterSetName = 'Member', DontShow)]
    [ValidateNotNullOrEmpty()]
    [string] $RunDirectory,

    [Parameter(Mandatory, ParameterSetName = 'Member', DontShow)]
    [ValidatePattern('^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$')]
    [string] $RunId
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
$script:GovernanceRoleNames = @(
    'Tenant Governance Administrator'
    'Tenant Governance Relationship Administrator'
)
# Feste Built-in-Role-Template-IDs in Microsoft Entra ID (Fallback, falls roleDefinition nicht expandiert ist).
$script:KnownGovernanceRoles = [ordered]@{
    '1981f584-96e9-4a6f-95b0-f522373f8fae' = 'Tenant Governance Administrator'
    'b8e31d83-1534-480f-9b10-0338ded51b7e' = 'Tenant Governance Relationship Administrator'
}
$script:DefaultActivationDurationMinutes = 60
$script:DefaultActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)'
$script:FreshTokenRequiredStatus = 'fresh-token-required'
$script:HandshakeStatusDataKey = 'GovernanceHandshakeStatus'
$script:PostActivationSession = $null
# Ergebnis der Prüfung, ob das Zugriffstoken die aktive Rolle im wids-Claim enthält (siehe Confirm-RoleInAccessToken).
$script:TokenRoleCheck = $null
# Gerätecode-Anmeldung statt Windows-Broker; das Member-Terminal übernimmt den Wert aus master-context.json.
$script:UseDeviceCode = [bool] $UseDeviceCode

$script:GuidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
$script:LogFilePath = $null
$script:DiagnosticEnabled = [bool] $Diagnostic -or ($VerbosePreference -eq 'Continue')
$script:DiagnosticPhase = if ($Phase -eq 'Member') { 'Member' } else { 'Master' }

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

function Protect-SensitiveText {
    <#
    .SYNOPSIS
        Entfernt Bearer- und JWT-Werte aus Diagnose- und Fehlermeldungen.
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
        Schreibt eine Meldung auf die Konsole und, falls aktiviert, mit UTC-Zeitstempel in die Logdatei.
    .DESCRIPTION
        ERROR wird rot ausgegeben, ohne selbst einen Fehler auszulösen; die Meldung bleibt im Member-Fenster
        lesbar. Master und Member schreiben dieselbe Logdatei; kurze Sperren werden mit drei Versuchen
        abgefangen, ein dauerhafter Fehler bricht den Ablauf nicht ab.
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

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            # Die Logdatei wird auch bei -WhatIf geschrieben.
            Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8 -WhatIf:$false
            return
        }
        catch {
            if ($attempt -eq 3) {
                Write-Warning "Die Logdatei konnte nicht geschrieben werden: $($_.Exception.Message)"
            }
            else {
                Start-Sleep -Milliseconds (100 * $attempt)
            }
        }
    }
}

function Write-DiagnosticLog {
    <#
    .SYNOPSIS
        Schreibt eine Diagnosezeile mit Phase und Prozess-ID; -Verbose aktiviert dieselbe Ausgabe.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO'
    )

    if (-not $script:DiagnosticEnabled) {
        return
    }

    $phase = if ([string]::IsNullOrWhiteSpace($script:DiagnosticPhase)) { 'Unbekannt' } else { $script:DiagnosticPhase }
    Write-Log -Level $Level -Message "[DIAGNOSTIC] [$phase] [PID $PID] $Message"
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

function ConvertFrom-JwtPayload {
    <#
    .SYNOPSIS
        Dekodiert ausschließlich die ausgewählten, nicht geheimen JWT-Claims für Diagnoseausgaben.
    .DESCRIPTION
        Der Tokenwert wird nie ausgegeben oder gespeichert. Scheitert die Dekodierung, bleibt die Diagnose leer;
        die Authentifizierung und der Handshake werden dadurch nicht verändert.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    $parts = $AccessToken.Split('.')

    if ($parts.Count -lt 2) {
        throw 'Der Access-Token enthält kein decodierbares Payload-Segment.'
    }

    $payloadText = $parts[1].Replace('-', '+').Replace('_', '/')
    $payloadText = $payloadText.PadRight($payloadText.Length + (4 - $payloadText.Length % 4) % 4, '=')
    $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payloadText)) |
        ConvertFrom-Json -ErrorAction Stop

    return [pscustomobject]@{
        tid  = [string] (Get-SafeProperty -InputObject $payload -Name 'tid')
        upn  = [string] (Get-SafeProperty -InputObject $payload -Name 'upn')
        appid = [string] (Get-SafeProperty -InputObject $payload -Name 'appid')
        scp  = [string] (Get-SafeProperty -InputObject $payload -Name 'scp')
        wids = [string[]] @(Get-SafeArray -InputObject $payload -Name 'wids')
        amr  = [string[]] @(Get-SafeArray -InputObject $payload -Name 'amr')
        iat  = Get-SafeProperty -InputObject $payload -Name 'iat'
        exp  = Get-SafeProperty -InputObject $payload -Name 'exp'
    }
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

function Get-AccessTokenClaims {
    <#
    .SYNOPSIS
        Liest /me als HttpResponseMessage und liefert ausschließlich ausgewählte, nicht geheime JWT-Claims.
    .DESCRIPTION
        Der Tokenwert wird nur im Speicher dekodiert und weder ausgegeben noch gespeichert. Ist die Antwort des
        installierten SDK nicht auswertbar, liefert die Funktion Readable = $false mit der Begrenzung; der
        Handshake wird dadurch nie abgebrochen.
    .OUTPUTS
        PSCustomObject mit Readable, Claims (tid, upn, appid, scp, wids, amr, iat, exp) und Limitation.
    #>
    $response = $null

    try {
        $response = Invoke-Graph -Method GET -Uri ($script:MeEndpoint + '?$select=id') -OutputType HttpResponseMessage
        $requestMessage = Get-SafeProperty -InputObject $response -Name 'RequestMessage'
        $headers = Get-SafeProperty -InputObject $requestMessage -Name 'Headers'
        $authorization = $null

        try {
            $authorization = $headers.Authorization
        }
        catch {
            foreach ($header in @($headers)) {
                if ([string] $header.Key -ieq 'Authorization') {
                    $authorization = ([string[]] @($header.Value) -join ',')
                    break
                }
            }
        }

        $scheme = [string] (Get-SafeProperty -InputObject $authorization -Name 'Scheme')
        $token = [string] (Get-SafeProperty -InputObject $authorization -Name 'Parameter')

        if (
            ([string]::IsNullOrWhiteSpace($scheme) -or [string]::IsNullOrWhiteSpace($token)) -and
            $authorization -is [string]
        ) {
            $authorizationParts = $authorization.Split(' ', 2, [System.StringSplitOptions]::RemoveEmptyEntries)

            if ($authorizationParts.Count -eq 2) {
                $scheme = $authorizationParts[0]
                $token = $authorizationParts[1]
            }
        }

        if ($scheme -ne 'Bearer' -or [string]::IsNullOrWhiteSpace($token)) {
            return [pscustomobject]@{
                Readable   = $false
                Claims     = $null
                Limitation = 'HttpResponseMessage exposes no Authorization header parameter'
            }
        }

        return [pscustomobject]@{
            Readable   = $true
            Claims     = ConvertFrom-JwtPayload -AccessToken $token
            Limitation = ''
        }
    }
    catch {
        $message = Protect-SensitiveText -Value $_.Exception.Message

        return [pscustomobject]@{
            Readable   = $false
            Claims     = $null
            Limitation = "Die lokale Claims-Auswertung war nicht verfügbar ($message)"
        }
    }
    finally {
        if ($null -ne $response -and $response -is [System.IDisposable]) {
            $response.Dispose()
        }
    }
}

function Write-TokenClaimsDiagnostic {
    <#
    .SYNOPSIS
        Protokolliert ausschließlich ausgewählte JWT-Claims des aktuellen Zugriffstokens.
    .DESCRIPTION
        Nur mit -Diagnostic oder -Verbose. Ist der Claim nicht lesbar, wird nur die Begrenzung protokolliert.
    #>
    param(
        [string] $Stage = 'Nach Anmeldung',

        [string] $ExpectedRoleDefinitionId = '',

        [AllowNull()]
        [object] $TokenClaimsResult = $null
    )

    if (-not $script:DiagnosticEnabled) {
        return
    }

    $result = if ($null -ne $TokenClaimsResult) {
        $TokenClaimsResult
    }
    else {
        Get-AccessTokenClaims
    }

    if (-not $result.Readable) {
        Write-DiagnosticLog -Level WARN -Message (
            "TokenClaims Stage=$Stage Limitation=$($result.Limitation); no token was written."
        )
        return
    }

    $claims = $result.Claims
    $claimJson = $claims | ConvertTo-Json -Depth 5 -Compress
    $roleInWids = ''

    if ($ExpectedRoleDefinitionId) {
        $roleInWids = [bool] ($claims.wids -contains $ExpectedRoleDefinitionId)
    }

    Write-DiagnosticLog -Message (
        "TokenClaims Stage=$Stage ExpectedRoleDefinitionId=$ExpectedRoleDefinitionId " +
        "RoleInWids=$roleInWids Claims=$claimJson"
    )
}

function Write-AuthenticationDiagnostics {
    <#
    .SYNOPSIS
        Protokolliert Kontextdaten und ausgewählte Token-Claims nach einer Anmeldung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Stage,

        [long] $ElapsedMilliseconds = 0,

        [string] $ExpectedRoleDefinitionId = '',

        [AllowNull()]
        [object] $TokenClaimsResult = $null
    )

    if (-not $script:DiagnosticEnabled) {
        return
    }

    $context = Get-MgContext -ErrorAction SilentlyContinue

    if ($null -eq $context) {
        Write-DiagnosticLog -Level WARN -Message "AuthContext Stage=$Stage Context=null"
        return
    }

    $account = [string] (Get-SafeProperty -InputObject $context -Name 'Account')
    $tenantId = [string] (Get-SafeProperty -InputObject $context -Name 'TenantId')
    $clientId = [string] (Get-SafeProperty -InputObject $context -Name 'ClientId')
    $authType = [string] (Get-SafeProperty -InputObject $context -Name 'AuthType')
    $credentialType = [string] (Get-SafeProperty -InputObject $context -Name 'TokenCredentialType')
    $contextScope = [string] (Get-SafeProperty -InputObject $context -Name 'ContextScope')
    $appName = [string] (Get-SafeProperty -InputObject $context -Name 'AppName')
    $scopes = ([string[]] @(Get-SafeArray -InputObject $context -Name 'Scopes') -join ',')
    $promptHint = if ($ElapsedMilliseconds -le 0) {
        'NotMeasured'
    }
    elseif ($ElapsedMilliseconds -lt 5000) {
        'CachedOrFastHeuristic'
    }
    else {
        'InteractiveOrSlowHeuristic'
    }

    Write-DiagnosticLog -Message (
        "AuthContext Stage=$Stage Account=$account TenantId=$tenantId ClientId=$clientId AuthType=$authType " +
        "TokenCredentialType=$credentialType ContextScope=$contextScope AppName=$appName Scopes=$scopes " +
        "ElapsedMs=$ElapsedMilliseconds PromptHint=$promptHint SdkPromptIndicator=Unavailable"
    )
    $claimsDiagnosticParameters = @{
        Stage                    = $Stage
        ExpectedRoleDefinitionId = $ExpectedRoleDefinitionId
        TokenClaimsResult        = $TokenClaimsResult
    }
    Write-TokenClaimsDiagnostic @claimsDiagnosticParameters
}

# ---------------------------------------------------------------------------
# Authentifizierung
# ---------------------------------------------------------------------------

function Resolve-TenantId {
    <#
    .SYNOPSIS
        Liefert die Tenant-GUID zu einer Domäne; bei Fehlern $null.
    .DESCRIPTION
        Kein Graph-Aufruf: Abgefragt wird der öffentliche Metadatenendpunkt von login.microsoftonline.com
        ohne Anmeldung. Fehler, etwa ein blockierter Endpunkt, werden nicht gemeldet; die Funktion
        liefert dann $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Tenant
    )

    if ($Tenant -match '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        return $Tenant
    }

    try {
        $metadataUri = 'https://login.microsoftonline.com/{0}/v2.0/.well-known/openid-configuration' -f
            [uri]::EscapeDataString($Tenant)
        $metadata = Invoke-RestMethod -Uri $metadataUri -TimeoutSec 10 -ErrorAction Stop

        return ([uri] $metadata.issuer).Segments[1].Trim('/')
    }
    catch {
        return $null
    }
}

function Disconnect-GovernanceSession {
    <#
    .SYNOPSIS
        Beendet die Graph-Sitzung dieses Prozesses (nur den Speicher).
    .DESCRIPTION
        -SignOutFromBroker würde den gemeinsamen Windows-Broker leeren und Anmeldungen anderer Anwendungen
        (Visual Studio, Azure CLI) beenden. Der Parameter wird bewusst nie verwendet.
    #>
    $script:PostActivationSession = $null
    $script:TokenRoleCheck = $null

    if ($null -ne (Get-MgContext -ErrorAction SilentlyContinue)) {
        $null = Disconnect-MgGraph -ErrorAction SilentlyContinue
    }
}

function New-HandshakeStatusException {
    param(
        [Parameter(Mandatory)]
        [string] $Status,

        [Parameter(Mandatory)]
        [string] $Message,

        [AllowNull()]
        [System.Exception] $InnerException = $null
    )

    $exception = [System.InvalidOperationException]::new($Message, $InnerException)
    $exception.Data[$script:HandshakeStatusDataKey] = $Status
    return $exception
}

function Get-HandshakeStatusFromErrorRecord {
    param(
        [AllowNull()]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ($null -eq $ErrorRecord) {
        return ''
    }

    $exception = $ErrorRecord.Exception

    while ($null -ne $exception) {
        $status = [string] $exception.Data[$script:HandshakeStatusDataKey]

        if (-not [string]::IsNullOrWhiteSpace($status)) {
            return $status
        }

        $exception = $exception.InnerException
    }

    return ''
}

function Get-WamLoginOptionState {
    $setCommand = Get-Command -Name 'Set-MgGraphOption' -ErrorAction SilentlyContinue
    $getCommand = Get-Command -Name 'Get-MgGraphOption' -ErrorAction SilentlyContinue

    if ($null -eq $setCommand -or $null -eq $getCommand) {
        return [pscustomobject]@{
            Supported       = $false
            SetParameter    = ''
            Disabled        = $null
            UnsupportedText = 'Set-MgGraphOption or Get-MgGraphOption is unavailable in the installed authentication module.'
        }
    }

    $setParameter = if ($setCommand.Parameters.ContainsKey('DisableLoginByWAM')) {
        'DisableLoginByWAM'
    }
    elseif ($setCommand.Parameters.ContainsKey('EnableLoginByWAM')) {
        'EnableLoginByWAM'
    }
    else {
        ''
    }

    if (-not $setParameter) {
        return [pscustomobject]@{
            Supported       = $false
            SetParameter    = ''
            Disabled        = $null
            UnsupportedText = 'The installed Set-MgGraphOption does not expose a supported WAM enable/disable parameter.'
        }
    }

    $options = & $getCommand -ErrorAction Stop

    if ($null -eq $options) {
        return [pscustomobject]@{
            Supported       = $true
            SetParameter    = $setParameter
            Disabled        = $false
            UnsupportedText = ''
        }
    }

    $disabled = $null

    foreach ($propertyName in @('DisableLoginByWAM', 'DisableWAMForMSGraph')) {
        $property = $options.PSObject.Properties[$propertyName]

        if ($null -ne $property) {
            $disabled = if ($null -eq $property.Value) { $false } else { [bool] $property.Value }
            break
        }
    }

    if ($null -eq $disabled) {
        $enabledProperty = $options.PSObject.Properties['EnableLoginByWAM']

        if ($null -ne $enabledProperty) {
            $disabled = if ($null -eq $enabledProperty.Value) { $false } else { -not [bool] $enabledProperty.Value }
        }
    }

    if ($null -eq $disabled) {
        return [pscustomobject]@{
            Supported       = $false
            SetParameter    = $setParameter
            Disabled        = $null
            UnsupportedText = 'Get-MgGraphOption does not expose the state needed to restore the original WAM setting safely.'
        }
    }

    return [pscustomobject]@{
        Supported       = $true
        SetParameter    = $setParameter
        Disabled        = [bool] $disabled
        UnsupportedText = ''
    }
}

function Get-DisableLoginByWamLogValue {
    $getCommand = Get-Command -Name 'Get-MgGraphOption' -ErrorAction SilentlyContinue

    if ($null -eq $getCommand) {
        return 'unavailable (Get-MgGraphOption missing)'
    }

    try {
        $options = & $getCommand -ErrorAction Stop
    }
    catch {
        return "error ($(Protect-SensitiveText -Value $_.Exception.Message))"
    }

    if ($null -eq $options) {
        return 'null (unset; default False)'
    }

    $property = $options.PSObject.Properties['DisableLoginByWAM']

    if ($null -ne $property) {
        if ($null -eq $property.Value) {
            return 'null'
        }

        return [string] ([bool] $property.Value)
    }

    $fallback = $options.PSObject.Properties['DisableWAMForMSGraph']

    if ($null -ne $fallback -and $null -ne $fallback.Value) {
        return "$([bool] $fallback.Value) (from DisableWAMForMSGraph)"
    }

    $enabled = $options.PSObject.Properties['EnableLoginByWAM']

    if ($null -ne $enabled -and $null -ne $enabled.Value) {
        return "$(-not [bool] $enabled.Value) (from EnableLoginByWAM=$([bool] $enabled.Value))"
    }

    return 'unavailable (DisableLoginByWAM property missing)'
}

function Set-WamLoginDisabled {
    param(
        [Parameter(Mandatory)]
        [bool] $Disabled
    )

    $state = Get-WamLoginOptionState

    if (-not $state.Supported) {
        throw $state.UnsupportedText
    }

    $parameterValue = if ($state.SetParameter -eq 'DisableLoginByWAM') {
        $Disabled
    }
    else {
        -not $Disabled
    }
    $parameters = @{ ErrorAction = 'Stop' }
    $parameters[$state.SetParameter] = $parameterValue
    Set-MgGraphOption @parameters

    $readback = Get-WamLoginOptionState

    if (-not $readback.Supported -or $readback.Disabled -ne $Disabled) {
        throw (
            "Set-MgGraphOption did not expose the requested WAM state " +
            "(requested Disabled=$Disabled, readback=$($readback.Disabled))."
        )
    }
}

function Invoke-WithWamLoginDisabled {
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Action
    )

    $originalState = Get-WamLoginOptionState

    if (-not $originalState.Supported) {
        $exceptionParameters = @{
            Status  = $script:FreshTokenRequiredStatus
            Message = (
                'A fresh broker-free token is required, but the installed Graph authentication module ' +
                "cannot safely control the WAM setting. $($originalState.UnsupportedText)"
            )
        }
        throw (New-HandshakeStatusException @exceptionParameters)
    }

    $restoreNeeded = -not $originalState.Disabled
    $actionStarted = $false
    $failure = $null
    $restoreFailure = $null
    $result = $null
    Write-DiagnosticLog -Message (
        "WamOptionControl Parameter=$($originalState.SetParameter) OriginalDisabled=$($originalState.Disabled) " +
        "RestoreRequired=$restoreNeeded"
    )

    try {
        if ($restoreNeeded) {
            Set-WamLoginDisabled -Disabled $true
        }

        $disabledState = Get-WamLoginOptionState

        if (-not $disabledState.Supported -or -not $disabledState.Disabled) {
            throw (
                'The SDK still reports WAM as enabled after the attempted broker-bypass configuration.'
            )
        }

        $actionStarted = $true
        $result = & $Action
    }
    catch {
        $caught = $_

        if (-not $actionStarted) {
            $exceptionParameters = @{
                Status         = $script:FreshTokenRequiredStatus
                Message        = (
                    'A fresh broker-free token is required, but WAM could not be disabled safely: ' +
                    $caught.Exception.Message
                )
                InnerException = $caught.Exception
            }
            $failure = New-HandshakeStatusException @exceptionParameters
        }
        else {
            $failure = $caught
        }
    }
    finally {
        if ($restoreNeeded) {
            try {
                Set-WamLoginDisabled -Disabled $originalState.Disabled
                Write-DiagnosticLog -Message (
                    "WamOptionRestored Parameter=$($originalState.SetParameter) " +
                    "Disabled=$($originalState.Disabled)"
                )
            }
            catch {
                $restoreFailure = $_
            }
        }
    }

    if ($null -ne $restoreFailure) {
        $context = if ($null -ne $failure) {
            $failureText = if ($failure -is [System.Management.Automation.ErrorRecord]) {
                $failure.Exception.Message
            }
            else {
                [string] $failure.Message
            }
            " Original failure: $failureText"
        }
        else {
            ''
        }
        throw [System.InvalidOperationException]::new(
            "The original WAM setting could not be restored.$context Restore failure: $($restoreFailure.Exception.Message)",
            $restoreFailure.Exception
        )
    }

    if ($null -ne $failure) {
        throw $failure
    }

    return $result
}

function Connect-GovernanceTenant {
    <#
    .SYNOPSIS
        Meldet interaktiv an einem Tenant an (delegiert, nur im Prozessspeicher).
    .DESCRIPTION
        Eine vorhandene Graph-Sitzung dieses Prozesses wird vorher beendet, damit keine Tokens oder Scopes eines
        anderen Tenants wiederverwendet werden. Eine abgebrochene Anmeldung oder eine ausstehende
        Administratoreinwilligung wird als Authentifizierungsfehler mit dem ursprünglichen SDK-Fehlertext gemeldet.
        Vor jeder Diagnose oder Graph-Anfrage werden Tenant, delegierte Tokenart und alle erforderlichen Scopes
        geprüft. Bei einer erneuten Anmeldung muss ExpectedAccount mit dem zuerst angemeldeten Konto übereinstimmen.
        Mit $script:UseDeviceCode (Schalter -UseDeviceCode) erfolgt die Anmeldung per Gerätecode am Windows-Broker
        vorbei und liefert immer ein neues Token. Der SDK meldet den Gerätecode als Ausgabe; er wird sofort
        angezeigt, aber nicht in die Logdatei geschrieben.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $TenantId,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [Parameter(Mandatory)]
        [string[]] $Scopes,

        [string[]] $RequiredScopes = @(),

        [string] $ForbiddenTenantId = '',

        [string] $ExpectedAccount = '',

        [string] $ExpectedRoleDefinitionId = ''
    )

    Disconnect-GovernanceSession
    $signInStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $useDeviceCode = [bool] $script:UseDeviceCode

    $connectParameters = @{
        TenantId     = $TenantId
        Scopes       = $Scopes
        ContextScope = 'Process'
        NoWelcome    = $true
        ErrorAction  = 'Stop'
    }

    if ($useDeviceCode) {
        $connectParameters.UseDeviceCode = $true
    }

    $disableLoginByWam = Get-DisableLoginByWamLogValue
    Write-Log -Message "Before Connect-MgGraph ($TenantId): DisableLoginByWAM=$disableLoginByWam."

    $signInMode = if ($useDeviceCode) { 'DeviceCode' } else { 'Broker' }
    Write-DiagnosticLog -Message "SignIn Mode=$signInMode TenantId=$TenantId DisableLoginByWAM=$disableLoginByWam"

    try {
        if ($useDeviceCode) {
            Write-Log -Message (
                "Anmeldung per Gerätecode am Tenant '$TenantId': Die angezeigte Seite im Browser öffnen, den Code " +
                'eingeben und die Anmeldung vollständig abschließen.'
            )
            Write-Log -Message (
                'Blockiert die Browserseite die Anmeldung (etwa mit "Genehmigung erforderlich", weil die ' +
                'Administratoreinwilligung fehlt), erscheint hier kein Fehler: Das Fenster wartet, bis der Code ' +
                'abläuft (typisch 15 Minuten). Dann das Fenster schließen und die Einwilligung von einem ' +
                'Administrator des Tenants erteilen lassen (README: Einmalige Administratoreinwilligung).'
            )
            Connect-MgGraph @connectParameters | ForEach-Object { Write-Host ([string] $_) }
        }
        else {
            $null = Connect-MgGraph @connectParameters
        }

        $signInStopwatch.Stop()
    }
    catch {
        $failure = $_
        Disconnect-GovernanceSession
        $signInStopwatch.Stop()
        Write-DiagnosticLog -Level WARN -Message (
            "AuthContext Stage=Connect-MgGraphFailed TenantId=$TenantId ElapsedMs=$($signInStopwatch.ElapsedMilliseconds) " +
            "Error=$([string] (Protect-SensitiveText -Value $failure.Exception.Message))"
        )

        $detail = [string] $failure.Exception.Message

        if ($failure.ErrorDetails -and $failure.ErrorDetails.Message) {
            $detail += ' ' + [string] $failure.ErrorDetails.Message
        }

        $originalError = Protect-SensitiveText -Value $detail.Trim()

        if ($useDeviceCode) {
            throw (
                "Die Anmeldung per Gerätecode am Tenant '$TenantId' wurde nicht abgeschlossen; es wurde kein " +
                'verwendbarer Microsoft-Graph-Token übernommen. Prüfen Sie, ob der Code rechtzeitig auf der ' +
                'angezeigten Seite eingegeben und die Anmeldung dort vollständig abgeschlossen wurde, danach MFA und ' +
                'die Administratoreinwilligung (Entra Admin Center: Enterprise-Anwendungen > ' +
                'Administratoreinwilligungsanforderungen). Sperrt Conditional Access den Gerätecode-Flow (in ' +
                'produktiven Tenants häufig), steht diese Anmeldeart nicht zur Verfügung. ' +
                "Ursprünglicher Fehler: $originalError"
            )
        }

        if ($originalError -match '(?i)user\s+canceled|user\s+cancelled|canceled\s+authentication|cancelled\s+authentication|Abbruch durch Benutzer') {
            throw (
                "Die interaktive Anmeldung am Tenant '$TenantId' wurde abgebrochen; es wurde kein verwendbarer " +
                'Microsoft-Graph-Token übernommen. Das WAM-/Browserfenster kann hinter anderen Fenstern liegen. ' +
                'Beim nächsten Versuch das Anmeldefenster in den Vordergrund holen und die Anmeldung vollständig ' +
                "abschließen. Ursprünglicher Fehler: $originalError"
            )
        }

        throw (
            "Die interaktive Anmeldung am Tenant '$TenantId' wurde nicht abgeschlossen; es wurde kein " +
            'verwendbarer Microsoft-Graph-Token übernommen. Prüfen Sie zuerst, ob das Anmeldefenster verdeckt war ' +
            'oder die Anmeldung abgebrochen wurde, und danach MFA, Conditional Access sowie den lokalen ' +
            'Windows-Anmeldebroker. Falls der Anmeldedialog ausdrücklich eine Administratoreinwilligung anfordert, ' +
            'muss die entsprechende Anfrage genehmigt oder ausstehend geprüft werden (Entra Admin Center: ' +
            'Enterprise-Anwendungen > Administratoreinwilligungsanforderungen). ' +
            "Ursprünglicher Fehler: $originalError"
        )
    }

    $effectiveRequiredScopes = if ($RequiredScopes.Count -gt 0) {
        $RequiredScopes
    }
    else {
        $Scopes
    }
    $assertParameters = @{
        ExpectedTenantId  = $ExpectedTenantId
        RequiredScopes    = $effectiveRequiredScopes
        ForbiddenTenantId = $ForbiddenTenantId
        ExpectedAccount   = $ExpectedAccount
    }
    $observedContext = Get-MgContext -ErrorAction SilentlyContinue

    if ($null -eq $observedContext) {
        Disconnect-GovernanceSession
        throw "Die Anmeldung für den erwarteten Tenant $ExpectedTenantId wurde nicht abgeschlossen; es besteht keine Microsoft-Graph-Sitzung."
    }

    $observedAccount = [string] $observedContext.Account
    $observedTenantId = [string] $observedContext.TenantId

    if ([string]::IsNullOrWhiteSpace($observedAccount)) {
        $observedAccount = '(account unavailable)'
    }

    Write-Log -Message "Signed in as $observedAccount in $observedTenantId."

    try {
        $session = Assert-GraphContext @assertParameters
    }
    catch {
        Disconnect-GovernanceSession
        throw
    }

    $contextScope = [string] (Get-SafeProperty -InputObject $observedContext -Name 'ContextScope')
    $authType = [string] (Get-SafeProperty -InputObject $observedContext -Name 'AuthType')
    $tokenCredentialType = [string] (Get-SafeProperty -InputObject $observedContext -Name 'TokenCredentialType')

    if ([string]::IsNullOrWhiteSpace($contextScope)) {
        $contextScope = 'unavailable'
    }

    if ([string]::IsNullOrWhiteSpace($authType)) {
        $authType = 'unavailable'
    }

    if ([string]::IsNullOrWhiteSpace($tokenCredentialType)) {
        $tokenCredentialType = 'unavailable'
    }

    $tokenClaimsResult = Get-AccessTokenClaims
    $tokenIssuedText = 'unavailable'

    if ($null -ne $tokenClaimsResult -and [bool] $tokenClaimsResult.Readable -and $null -ne $tokenClaimsResult.Claims) {
        $issuedUtc = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $tokenClaimsResult.Claims -Name 'iat')

        if ($null -ne $issuedUtc) {
            $tokenIssuedText = Format-UtcAndLocalTime -Utc $issuedUtc
        }
    }
    elseif ($null -ne $tokenClaimsResult -and -not [string]::IsNullOrWhiteSpace([string] $tokenClaimsResult.Limitation)) {
        $tokenIssuedText = "unavailable ($($tokenClaimsResult.Limitation))"
    }

    Write-Log -Message (
        "After Connect-MgGraph: ContextScope=$contextScope, AuthType=$authType, " +
        "TokenCredentialType=$tokenCredentialType, TokenIssued=$tokenIssuedText."
    )

    $authenticationDiagnosticParameters = @{
        Stage                    = 'AfterConnect-MgGraph'
        ElapsedMilliseconds      = $signInStopwatch.ElapsedMilliseconds
        ExpectedRoleDefinitionId = $ExpectedRoleDefinitionId
        TokenClaimsResult        = $tokenClaimsResult
    }
    Write-AuthenticationDiagnostics @authenticationDiagnosticParameters

    return $session
}

function Assert-GraphContext {
    <#
    .SYNOPSIS
        Prüft die aktuelle Graph-Sitzung (Tenant, Anmeldeart, Scopes) und bricht bei Abweichung ab.
    .DESCRIPTION
        Der Tenant muss dem erwarteten entsprechen (GUID-Vergleich), die Anmeldung muss delegiert sein und alle
        benötigten Scopes müssen im Token enthalten sein. Mit -ForbiddenTenantId wird ein bestimmter Tenant
        ausgeschlossen (der Member darf nicht im Master angemeldet sein).
    .OUTPUTS
        PSCustomObject mit TenantId, Account und Scopes der geprüften Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [string] $ForbiddenTenantId = '',

        [string] $ExpectedAccount = ''
    )

    $context = Get-MgContext -ErrorAction SilentlyContinue

    if ($null -eq $context) {
        throw "Die Anmeldung für den erwarteten Tenant $ExpectedTenantId wurde nicht abgeschlossen; es besteht keine Microsoft-Graph-Sitzung."
    }

    $contextTenant = [string] $context.TenantId

    if ($ForbiddenTenantId -and $contextTenant -eq $ForbiddenTenantId) {
        throw (
            "Die Anmeldung erfolgte im Master-Tenant $contextTenant; erwartet wird der Member-Tenant " +
            "$ExpectedTenantId. Bitte mit einem Konto des Member-Tenants erneut anmelden."
        )
    }

    if ($contextTenant -ne $ExpectedTenantId) {
        throw (
            "Die Anmeldung erfolgte im Tenant $contextTenant; erwartet wird $ExpectedTenantId. " +
            "Bitte erneut anmelden und ein Konto des Tenants $ExpectedTenantId auswählen."
        )
    }

    if ([string] $context.AuthType -ne 'Delegated') {
        throw "Die Anmeldeart ist '$($context.AuthType)'; erwartet wird eine delegierte Anmeldung."
    }

    $grantedScopes = @($context.Scopes)
    $missingScopes = @($RequiredScopes | Where-Object { $grantedScopes -notcontains $_ })

    if ($missingScopes.Count -gt 0) {
        throw "Dem Token fehlen Berechtigungen: $($missingScopes -join ', ')."
    }

    $account = [string] $context.Account

    if ([string]::IsNullOrWhiteSpace($account)) {
        throw (
            "Die Anmeldung im Tenant $contextTenant enthält keine verwendbare Kontokennung. " +
            'Bitte die Anmeldung mit dem vorgesehenen Konto wiederholen.'
        )
    }

    if (
        -not [string]::IsNullOrWhiteSpace($ExpectedAccount) -and
        -not [string]::Equals($account, $ExpectedAccount, [System.StringComparison]::OrdinalIgnoreCase)
    ) {
        throw (
            "Die erneute Anmeldung im Tenant $contextTenant erfolgte als '$account'; " +
            "erwartet wird dasselbe Konto '$ExpectedAccount' wie bei der ersten Anmeldung. " +
            'Bitte die Anmeldung abbrechen und mit diesem Konto wiederholen.'
        )
    }

    return [pscustomobject]@{
        TenantId = $contextTenant
        Account  = $account
        Scopes   = $grantedScopes
    }
}

# ---------------------------------------------------------------------------
# Microsoft Graph
# ---------------------------------------------------------------------------

$script:MasterForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Master greift keine ausreichende Verzeichnisrolle ('Tenant Governance " +
    "Administrator' oder 'Tenant Governance Relationship Administrator'). Ist die Rolle in PIM aktiv, enthält das " +
    'Zugriffstoken sie vermutlich nicht: Rollen stehen im Claim wids und werden nur bei der Ausstellung eines Tokens ' +
    'übernommen; ein vor der Aktivierung ausgestelltes Token kann vom Windows-Anmeldebroker zwischengespeichert ' +
    'sein. Weitere mögliche Ursachen: PIM-Replikation noch ausstehend, Aktivierung durch -WhatIf übersprungen oder ' +
    'fehlende Administratoreinwilligung für die TenantGovernance-Berechtigungen.'
)
$script:MemberForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Member greift die Rolle 'Tenant Governance Administrator' nicht. Ist sie in " +
    'PIM aktiv, enthält das Zugriffstoken sie vermutlich nicht (vor der Aktivierung ausgestellt oder vom ' +
    'Windows-Anmeldebroker zwischengespeichert). Weitere mögliche Ursachen: PIM-Replikation noch ausstehend oder ' +
    'fehlende Administratoreinwilligung für TenantGovernance-Invitation.ReadWrite.All.'
)
$script:StaleTokenPreventionHint = (
    'Im Regelbetrieb die Rolle im Entra Admin Center aktivieren, bevor das erste Token ausgestellt wird; das hilft ' +
    'nicht mehr, wenn der Windows-Broker bereits ein älteres Token zwischengespeichert hat.'
)
# Zeitversatz zwischen dem Claim iat und der tatsächlichen Ausstellung eines Tokens (siehe Confirm-RoleInAccessToken).
$script:TokenIssuedAtSkewSeconds = 300

function Get-StaleTokenRemedyText {
    <#
    .SYNOPSIS
        Liefert den kurzen nächsten Schritt für ein nicht verwendbares Zugriffstoken.
    .DESCRIPTION
        Ein normaler Neustart wird nicht als Abhilfe empfohlen, weil WAM dasselbe bis etwa 24 Stunden gültige Token
        zurückliefern kann. Ob das WAM-Abschalten mit der Standard-ClientId wirksam ist, wird über den Token-Claim
        verifiziert. Gerätecode bleibt eine explizite, nicht automatische Alternative.
    #>
    if ($script:UseDeviceCode) {
        return (
            'Nächster Schritt: den Vorgang stoppen und einen vom Tenant freigegebenen brokerfreien Sign-in prüfen; ' +
            'ein normaler Neustart ist keine Abhilfe.'
        )
    }

    return (
        'Nächster Schritt: eine ausdrücklich genehmigte brokerfreie Anmeldung ausführen; -UseDeviceCode ist nur ein ' +
        'expliziter Lab-Pfad, falls Conditional Access ihn erlaubt. Ein normaler Neustart ist keine Abhilfe.'
    )
}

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
        Erzeugt für einen mit SkipHttpErrorCheck gelesenen Fehler ein zum bisherigen Graph-Pfad passendes ErrorRecord.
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

function Get-GraphDiagnosticStatus {
    <#
    .SYNOPSIS
        Liefert den Statuscode aus dem Response-Kontext oder, falls nötig, aus dem Fehlertext.
    #>
    param(
        [AllowNull()]
        [object] $StatusCode,

        [string] $ErrorText = ''
    )

    if ($ErrorText -match '\b(?<status>[45]\d{2})\b') {
        return [int] $Matches.status
    }

    try {
        $status = [int] $StatusCode

        if ($status -gt 0) {
            return $status
        }
    }
    catch {
    }

    return 0
}

function Write-GraphRequestDiagnostic {
    <#
    .SYNOPSIS
        Schreibt strukturierte Diagnosewerte einer Graph-Anfrage, ohne Anfragekörper oder Bearer-Token.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [int] $StatusCode,

        [AllowNull()]
        [object] $Headers,

        [long] $ElapsedMilliseconds,

        [int] $Attempt,

        [int] $MaximumAttempts,

        [string] $Result = 'Success',

        [string] $ErrorCode = '',

        [string] $ErrorMessage = ''
    )

    if (-not $script:DiagnosticEnabled) {
        return
    }

    $requestId = Get-GraphHeaderValue -Headers $Headers -Name 'request-id'
    $clientRequestId = Get-GraphHeaderValue -Headers $Headers -Name 'client-request-id'
    $date = Get-GraphHeaderValue -Headers $Headers -Name 'date'

    Write-DiagnosticLog -Message (
        "GraphRequest Method=$Method Uri=$Uri StatusCode=$StatusCode RequestId=$requestId " +
        "ClientRequestId=$clientRequestId Date=$date ElapsedMs=$ElapsedMilliseconds Attempt=$Attempt/$MaximumAttempts " +
        "RetryNumber=$([Math]::Max(0, $Attempt - 1)) Result=$Result ErrorCode=$ErrorCode ErrorMessage=" +
        "'$(Protect-SensitiveText -Value $ErrorMessage)'"
    )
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

function Get-GraphFailureMessage {
    <#
    .SYNOPSIS
        Bildet aus einem Graph-Fehler eine lesbare Meldung; HTTP 403 wird durch den übergebenen Hinweis ersetzt.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $ForbiddenMessage = ''
    )

    if ($ForbiddenMessage -and (Test-GraphForbidden -ErrorRecord $ErrorRecord)) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord
        $actual = "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"
        $diagnosis = ''

        if ($null -ne $script:TokenRoleCheck -and [string] $script:TokenRoleCheck['State'] -in @('Missing', 'Stale')) {
            $diagnosis = " Diagnose: $($script:TokenRoleCheck['Summary'])"
        }

        return "Microsoft Graph meldet HTTP 403: $actual.$diagnosis Mögliche Ursachen (Hinweise): $ForbiddenMessage"
    }

    return (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
}

function Invoke-Graph {
    <#
    .SYNOPSIS
        Führt eine Graph-Anfrage aus (einzige Stelle mit Invoke-MgGraphRequest).
    .DESCRIPTION
        Wiederholt bei Drosselung (HTTP 429), bei Gruppen, die dem Governance-Dienst kurz nach dem Anlegen noch
        unbekannt sind (HTTP 400 "Group <id> does not exist"), bei HTTP 404 auf Lesezugriffe der Ressourcen
        governanceInvitations und governanceRequests (Propagation nach dem Anlegen) sowie kurzzeitig bei HTTP 403
        auf /tenantGovernance/-Aufrufe unmittelbar nach einer PIM-Rollenaktivierung in dieser Sitzung (Wartezeit auf
        die Verzeichnisreplikation; bei nicht lesbarem wids-Claim zusätzlich einmalige Tokenerneuerung mit
        Prüfung desselben Kontos): höchstens 7 Versuche,
        Wartezeit 4, 8, 16, danach 30 Sekunden; Retry-After wird nicht ausgewertet. Andere Fehler, auch ein
        gewöhnliches HTTP 403 ohne vorherige PIM-Aktivierung, werden sofort weitergegeben.
    .PARAMETER Body
        Optional. Wird mit ConvertTo-Json (Tiefe 30) als application/json gesendet.
    .PARAMETER Headers
        Optional. Zusätzliche Anfrage-Header.
    .PARAMETER OutputType
        Optional. PSObject für reguläre Aufrufe; HttpResponseMessage nur für die lokale Diagnose des JWT-Claims.
    .OUTPUTS
        PSObject oder HttpResponseMessage gemäß OutputType.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [hashtable] $Headers,

        [ValidateSet('PSObject', 'HttpResponseMessage')]
        [string] $OutputType = 'PSObject'
    )

    $requestParameters = @{
        Method                  = $Method
        Uri                     = $Uri
        OutputType              = $OutputType
        SkipHttpErrorCheck      = $true
        StatusCodeVariable      = 'graphStatusCode'
        ResponseHeadersVariable = 'graphResponseHeaders'
        ErrorAction             = 'Stop'
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress
        $requestParameters.ContentType = 'application/json'
    }

    if ($PSBoundParameters.ContainsKey('Headers')) {
        $requestParameters.Headers = $Headers
    }

    # Frisch angelegte Einladungen und Requests sind für Lesezugriffe zunächst nicht überall sichtbar.
    $propagationRead = ($Method -eq 'GET') -and ($Uri -match '/tenantGovernance/governance(Invitations|Requests)')
    $maximumAttempts = 7
    $maximumRetries = $maximumAttempts - 1

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        $graphStatusCode = $null
        $graphResponseHeaders = $null
        $attemptStopwatch = [System.Diagnostics.Stopwatch]::StartNew()

        try {
            $response = Invoke-MgGraphRequest @requestParameters
            $attemptStopwatch.Stop()
            $statusCode = Get-GraphDiagnosticStatus -StatusCode $graphStatusCode

            if ($statusCode -eq 0 -and $response -is [System.Net.Http.HttpResponseMessage]) {
                $statusCode = [int] $response.StatusCode
            }

            if ($statusCode -gt 0 -and ($statusCode -lt 200 -or $statusCode -ge 300)) {
                $errorInfo = Get-GraphErrorInfo -Value $response -FallbackMessage "HTTP $statusCode"
                $record = New-GraphHttpErrorRecord -StatusCode $statusCode -Code $errorInfo.Code -Message $errorInfo.Message
                throw $record
            }

            $diagnosticParameters = @{
                Method              = $Method
                Uri                 = $Uri
                StatusCode          = $statusCode
                Headers             = $graphResponseHeaders
                ElapsedMilliseconds = $attemptStopwatch.ElapsedMilliseconds
                Attempt             = $attempt
                MaximumAttempts     = $maximumAttempts
                Result              = 'Success'
            }
            Write-GraphRequestDiagnostic @diagnosticParameters

            if (
                $statusCode -ge 200 -and
                $statusCode -lt 300 -and
                $Uri -match '/tenantGovernance/' -and
                $null -ne $script:PostActivationSession -and
                -not (Get-SafeProperty -InputObject $script:PostActivationSession -Name 'FirstTenantGovernanceSuccessUtc')
            ) {
                $script:PostActivationSession['FirstTenantGovernanceSuccessUtc'] = [DateTime]::UtcNow
                $elapsedAfterProvisioning = (
                    [DateTime]::UtcNow -
                    [DateTime] $script:PostActivationSession['ProvisionedUtc']
                ).TotalSeconds
                Write-DiagnosticLog -Message (
                    "PimToTenantGovernanceSuccess RoleDefinitionId=$($script:PostActivationSession['RoleDefinitionId']) " +
                    "ElapsedSeconds=$([Math]::Round($elapsedAfterProvisioning, 3))"
                )
            }

            return $response
        }
        catch {
            $errorRecord = $_
            $errorText = Get-GraphErrorText -ErrorRecord $errorRecord
            $attemptStopwatch.Stop()
            $statusCode = Get-GraphDiagnosticStatus -StatusCode $graphStatusCode -ErrorText $errorText
            $errorInfo = Get-GraphErrorInfo -Value $errorRecord -FallbackMessage $errorText
            $diagnosticParameters = @{
                Method              = $Method
                Uri                 = $Uri
                StatusCode          = $statusCode
                Headers             = $graphResponseHeaders
                ElapsedMilliseconds = $attemptStopwatch.ElapsedMilliseconds
                Attempt             = $attempt
                MaximumAttempts     = $maximumAttempts
                Result              = 'Failure'
                ErrorCode           = $errorInfo.Code
                ErrorMessage        = $errorInfo.Message
            }
            Write-GraphRequestDiagnostic @diagnosticParameters

            $throttled = $errorText -match '(?i)\b429\b|TooManyRequests'
            # Frisch angelegte Gruppen sind dem Governance-Dienst erst nach einiger Zeit bekannt.
            $groupNotReplicated = $errorText -match '(?i)Group\s+[0-9a-f-]{36}\s+does not exist'
            $notYetVisible = $propagationRead -and ($errorText -match '(?i)\b404\b|NotFound|ResourceNotFound')
            $postActivationForbidden = $false

            if (
                $null -ne $script:PostActivationSession -and
                $Uri -match '/tenantGovernance/' -and
                (Test-GraphForbidden -ErrorRecord $errorRecord)
            ) {
                $elapsed = ([DateTime]::UtcNow - $script:PostActivationSession['ActivatedUtc']).TotalSeconds
                $postActivationForbidden = $elapsed -le [double] $script:PostActivationSession['PropagationSeconds']
            }

            $retryable = $throttled -or $groupNotReplicated -or $notYetVisible -or $postActivationForbidden

            if ($attempt -eq $maximumAttempts -or -not $retryable) {
                $stopReason = if ($attempt -eq $maximumAttempts) {
                    "MaximumAttemptsReached ($maximumAttempts attempts, $maximumRetries retries)"
                }
                elseif ($postActivationForbidden) {
                    'SessionRenewalOrPropagationFailed'
                }
                elseif (
                    $null -ne $script:PostActivationSession -and
                    $Uri -match '/tenantGovernance/' -and
                    (Test-GraphForbidden -ErrorRecord $errorRecord)
                ) {
                    'PostActivationPropagationWindowExpired'
                }
                else {
                    'NotRetryable'
                }
                Write-DiagnosticLog -Message (
                    "GraphRetryStop StopReason=$stopReason Attempt=$attempt/$maximumAttempts " +
                    "RetryNumber=$([Math]::Max(0, $attempt - 1)) StatusCode=$statusCode ErrorCode=$($errorInfo.Code) " +
                    "ErrorMessage='$(Protect-SensitiveText -Value $errorInfo.Message)'"
                )

                $redactedError = Protect-SensitiveText -Value $errorText

                if ($redactedError -ne $errorText) {
                    throw [System.InvalidOperationException]::new($redactedError, $errorRecord.Exception)
                }

                throw
            }

            $delay = [int] [Math]::Min(30, [Math]::Pow(2, $attempt + 1))

            if ($postActivationForbidden) {
                if (-not [bool] $script:PostActivationSession['TokenRefreshed']) {
                    $savedSession = $script:PostActivationSession
                    $savedSession['TokenRefreshed'] = $true
                    Write-Log -Level WARN -Message (
                        'HTTP 403 unmittelbar nach der PIM-Rollenaktivierung: Erneuere die Graph-Sitzung für ' +
                        "'$($savedSession['Account'])', damit die aktivierte Rolle im Token wirksam wird. " +
                        'Die erneute Anmeldung muss mit demselben Konto erfolgen.'
                    )
                    Write-Log -Level WARN -Message (
                        'Das erneute Anmeldefenster kann hinter anderen Fenstern liegen. Bitte in den Vordergrund ' +
                        'holen und die Anmeldung vollständig abschließen; ein Abbruch beendet diesen Vorgang.'
                    )
                    Write-AuthenticationDiagnostics -Stage 'BeforeSessionRenewal' -ExpectedRoleDefinitionId (
                        [string] $savedSession['RoleDefinitionId']
                    )

                    try {
                        $reconnectParameters = @{
                            TenantId                 = [string] $savedSession['TenantFqdn']
                            ExpectedTenantId         = [string] $savedSession['ExpectedTenantId']
                            Scopes                   = [string[]] $savedSession['ConnectScopes']
                            RequiredScopes           = [string[]] $savedSession['RequiredScopes']
                            ForbiddenTenantId        = [string] $savedSession['ForbiddenTenantId']
                            ExpectedAccount          = [string] $savedSession['Account']
                            ExpectedRoleDefinitionId = [string] $savedSession['RoleDefinitionId']
                        }
                        $null = Connect-GovernanceTenant @reconnectParameters
                    }
                    catch {
                        Write-DiagnosticLog -Level ERROR -Message (
                            'GraphRetryStop StopReason=SessionRenewalFailed ' +
                            "Attempt=$attempt/$maximumAttempts Error=$(
                                Protect-SensitiveText -Value $_.Exception.Message
                            )"
                        )
                        throw
                    }

                    $script:PostActivationSession = $savedSession
                }

                $reason = 'Die frisch aktivierte PIM-Rolle wird noch repliziert (HTTP 403)'
            }
            elseif ($groupNotReplicated) {
                $reason = 'Eine neu angelegte Gruppe ist noch nicht repliziert'
            }
            elseif ($notYetVisible) {
                $reason = 'Die Ressource ist noch nicht sichtbar (Propagation)'
            }
            else {
                $reason = 'Graph-Drosselung erkannt'
            }

            Write-Log -Level WARN -Message "$reason. Erneuter Versuch in $delay Sekunden ($attempt/$maximumRetries)."
            Write-DiagnosticLog -Message (
                "GraphRetry Reason=$reason Attempt=$attempt/$maximumAttempts RetryNumber=$attempt/$maximumRetries " +
                "WaitSeconds=$delay StatusCode=$statusCode ErrorCode=$($errorInfo.Code)"
            )
            Start-Sleep -Seconds $delay
        }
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
        Liest roleDefinitionId und Rollenname aus einer PIM-Zeitplaninstanz (expandiert oder über bekannte IDs).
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

    if (-not $displayName -and $roleDefinitionId) {
        foreach ($knownId in $script:KnownGovernanceRoles.Keys) {
            if ($knownId -eq $roleDefinitionId) {
                $displayName = [string] $script:KnownGovernanceRoles[$knownId]
                break
            }
        }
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

function Write-PimInstanceDiagnostics {
    <#
    .SYNOPSIS
        Protokolliert aktive oder aktivierbare PIM-Instanzen und deren aktuelle Gültigkeit.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Active', 'Eligible')]
        [string] $Kind,

        [object[]] $Instances = @(),

        [AllowNull()]
        [object] $Selected = $null
    )

    if (-not $script:DiagnosticEnabled) {
        return
    }

    $now = [DateTime]::UtcNow
    Write-DiagnosticLog -Message "PimLookup Kind=$Kind Count=$(@($Instances).Count)"

    foreach ($instance in @($Instances)) {
        if ($null -eq $instance) {
            continue
        }

        $entry = ConvertTo-ScheduleRoleEntry -Instance $instance
        $valid = Test-ScheduleInstanceValid -Instance $instance -ReferenceUtc $now
        $startText = if ($entry.StartUtc) { $entry.StartUtc.ToString('o') } else { '' }
        $endText = if ($entry.EndUtc) { $entry.EndUtc.ToString('o') } else { '' }
        Write-DiagnosticLog -Message (
            "PimInstance Kind=$Kind InstanceId=$($entry.InstanceId) RoleName=$($entry.RoleName) " +
            "RoleDefinitionId=$($entry.RoleDefinitionId) MemberType=$($entry.MemberType) " +
            "DirectoryScopeId=$($entry.DirectoryScopeId) StartUtc=$startText EndUtc=$endText Valid=$valid"
        )
    }

    $selectedText = if ($null -eq $Selected) {
        'none'
    }
    else {
        "$($Selected.RoleName) ($($Selected.RoleDefinitionId), $($Selected.MemberType))"
    }
    Write-DiagnosticLog -Message "PimLookupSelection Kind=$Kind Selected=$selectedText"
}

function Select-MatchingGovernanceRole {
    <#
    .SYNOPSIS
        Wählt aus gültigen PIM-Instanzen die erste Rolle gemäß der Prioritätsreihenfolge in -RoleName.
    #>
    param(
        [object[]] $Instances = @(),

        [Parameter(Mandatory)]
        [string[]] $RoleName
    )

    $now = [DateTime]::UtcNow
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($instance in @($Instances)) {
        if ($null -eq $instance) {
            continue
        }

        if (-not (Test-ScheduleInstanceValid -Instance $instance -ReferenceUtc $now)) {
            continue
        }

        $entries.Add((ConvertTo-ScheduleRoleEntry -Instance $instance))
    }

    foreach ($wantedName in $RoleName) {
        $wantedId = ''

        foreach ($knownId in $script:KnownGovernanceRoles.Keys) {
            if ([string] $script:KnownGovernanceRoles[$knownId] -eq $wantedName) {
                $wantedId = $knownId
                break
            }
        }

        foreach ($entry in $entries) {
            $nameMatches = $entry.RoleName -and ($entry.RoleName -eq $wantedName)
            $idMatches = $wantedId -and ($entry.RoleDefinitionId -eq $wantedId)

            if ($nameMatches -or $idMatches) {
                if (-not $entry.RoleName) {
                    $entry.RoleName = $wantedName
                }

                return $entry
            }
        }
    }

    return $null
}

function Get-ActiveGovernanceRole {
    <#
    .SYNOPSIS
        Prüft über v1.0 roleAssignmentScheduleInstances/filterByCurrentUser(on='principal'), ob eine der
        gesuchten Governance-Rollen für das angemeldete Konto bereits aktiv ist.
    #>
    param(
        [string[]] $RoleName = @($script:PrimaryGovernanceRoleName)
    )

    $uri = $script:RoleAssignmentInstancesEndpoint + '?$expand=roleDefinition($select=id,displayName)'
    $instances = @(Get-GraphCollection -Uri $uri)
    $selected = Select-MatchingGovernanceRole -Instances $instances -RoleName $RoleName
    Write-PimInstanceDiagnostics -Kind Active -Instances $instances -Selected $selected

    return $selected
}

function Get-EligibleGovernanceRole {
    <#
    .SYNOPSIS
        Prüft über v1.0 roleEligibilityScheduleInstances/filterByCurrentUser(on='principal'), ob das angemeldete
        Konto direkt oder über eine rollenzuweisbare Gruppe (z. B. GOV-PIE-*) für die Rolle berechtigt ist.
    #>
    param(
        [string[]] $RoleName = @($script:PrimaryGovernanceRoleName)
    )

    $uri = $script:RoleEligibilityInstancesEndpoint + '?$expand=roleDefinition($select=id,displayName)'
    $instances = @(Get-GraphCollection -Uri $uri)
    $selected = Select-MatchingGovernanceRole -Instances $instances -RoleName $RoleName
    Write-PimInstanceDiagnostics -Kind Eligible -Instances $instances -Selected $selected

    return $selected
}

function Get-PimFailureMessage {
    <#
    .SYNOPSIS
        Übersetzt typische PIM-Graph-Fehler (Richtlinienverstöße, fehlender Admin-Consent) in klare Hinweise.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $RoleName = $script:PrimaryGovernanceRoleName,

        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes
    )

    $text = (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()

    if ($text -match '(?i)ExpirationRule|maximum\s+allowed\s+duration|maximal\s+zulässige\s+Dauer') {
        return (
            "Die PIM-Aktivierung der Rolle '$RoleName' wurde abgelehnt (ExpirationRule): Die angeforderte " +
            "Dauer von $DurationMinutes Minuten überschreitet die in der PIM-Richtlinie erlaubte Höchstdauer. " +
            'Bitte -RoleActivationDurationMinutes verringern.'
        )
    }

    if ($text -match '(?i)MfaRule|AuthenticationContext|Multi-Factor|claims') {
        return (
            "Die PIM-Aktivierung der Rolle '$RoleName' verlangt MFA oder einen Conditional-Access-" +
            'Authentifizierungskontext, der in dieser Anmeldesitzung nicht erfüllt ist. Bitte mit MFA anmelden ' +
            'oder die Rolle vorab im Entra Admin Center aktivieren.'
        )
    }

    if ($text -match '(?i)TicketingRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$RoleName' Ticketangaben (TicketingRule). " +
            'Bitte -RoleActivationTicketNumber und -RoleActivationTicketSystem angeben.'
        )
    }

    if ($text -match '(?i)JustificationRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$RoleName' eine Begründung (JustificationRule). " +
            'Bitte -RoleActivationJustification angeben.'
        )
    }

    if ($text -match '(?i)EligibilityRule|RoleEligibilityScheduleRequest|not\s+eligible|SubjectNotFound') {
        return (
            "Für das angemeldete Konto besteht keine gültige PIM-Berechtigung (eligible) für die Rolle " +
            "'$RoleName'."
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
        Sendet einen unifiedRoleAssignmentScheduleRequest mit action = 'selfActivate'. Wurde die Rolle parallel
        bereits aktiviert (HTTP 400 RoleAssignmentExists), wird dies als Erfolg behandelt. Wartet der Antrag auf
        eine Genehmigung (PendingApproval / PendingAdminDecision), bricht die Funktion mit einem klaren Hinweis ab.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId,

        [string] $RoleName = $script:PrimaryGovernanceRoleName,

        [string] $DirectoryScopeId = '/',

        [ValidateRange(15, 1440)]
        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = ''
    )

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Aktivierung: $PrincipalId"
    }

    if ($RoleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Aktivierung: $RoleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace($DirectoryScopeId)) { '/' } else { $DirectoryScopeId }
    $isoDuration = [System.Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes($DurationMinutes))

    $body = [ordered]@{
        action           = 'selfActivate'
        principalId      = $PrincipalId
        roleDefinitionId = $RoleDefinitionId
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
            Write-DiagnosticLog -Message (
                "PimActivationRequest RoleName=$RoleName RoleDefinitionId=$RoleDefinitionId " +
                'Result=AlreadyActive Status=Provisioned'
            )
            return [pscustomobject]@{
                RequestId     = ''
                Status        = 'Provisioned'
                AlreadyActive = $true
            }
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleName $RoleName -DurationMinutes $DurationMinutes
        throw $failure
    }

    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')
    Write-DiagnosticLog -Message (
        "PimActivationRequest RoleName=$RoleName RoleDefinitionId=$RoleDefinitionId " +
        "RequestId=$requestId Status=$status DurationMinutes=$DurationMinutes"
    )

    if ($status -in @('PendingApproval', 'PendingAdminDecision')) {
        throw (
            "Die PIM-Aktivierung der Rolle '$RoleName' erfordert eine Genehmigung und wartet auf Freigabe " +
            "(Status: $status, Request-ID: $requestId). Bitte nach der Genehmigung erneut starten."
        )
    }

    if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked')) {
        throw "Die PIM-Aktivierung der Rolle '$RoleName' wurde nicht gewährt (Status: $status, Request-ID: $requestId)."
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
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RoleName,

        [int] $TimeoutSeconds = 60
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0
    $lastStatus = ''

    while ($true) {
        $attempt++
        $active = Get-ActiveGovernanceRole -RoleName @($RoleName)

        if ($null -ne $active) {
            if ($lastStatus -ne 'Active') {
                Write-DiagnosticLog -Message (
                    "PimActivationStatus RoleName=$RoleName Attempt=$attempt Status=Active " +
                    "RoleDefinitionId=$($active.RoleDefinitionId)"
                )
            }

            return $active
        }

        if ($lastStatus -ne 'Provisioning') {
            Write-DiagnosticLog -Message (
                "PimActivationStatus RoleName=$RoleName Attempt=$attempt Status=Provisioning"
            )
            $lastStatus = 'Provisioning'
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Aktivierung: Die Rolle '$RoleName' ist nach $TimeoutSeconds " +
                'Sekunden noch nicht als aktive Rollenzuweisung sichtbar.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Bereitstellung der aktivierten PIM-Rolle '$RoleName' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Get-RoleClaimStatus {
    <#
    .SYNOPSIS
        Prüft lokal, ob der wids-Claim des aktuellen Zugriffstokens die angegebene Rolle enthält.
    .OUTPUTS
        PSCustomObject mit State (Present, Missing oder Unknown), Claims und Limitation. Unknown bedeutet, dass der
        Claim mit dem installierten SDK nicht lesbar war; daraus wird dann nichts abgeleitet.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RoleDefinitionId
    )

    $result = Get-AccessTokenClaims

    if (-not $result.Readable) {
        return [pscustomobject]@{
            State      = 'Unknown'
            Claims     = $null
            Limitation = $result.Limitation
        }
    }

    $present = @($result.Claims.wids) -contains $RoleDefinitionId

    return [pscustomobject]@{
        State      = if ($present) { 'Present' } else { 'Missing' }
        Claims     = $result.Claims
        Limitation = ''
    }
}

function Confirm-RoleInAccessToken {
    <#
    .SYNOPSIS
        Prüft, ob das Zugriffstoken die in PIM aktive Rolle enthält und ob es nachweislich vor der Rolle ausgestellt wurde.
    .DESCRIPTION
        Rollen stehen im Claim wids und werden nur beim Ausstellen eines Tokens übernommen. PIM zeigt eine Rolle sofort
        als aktiv; ein früher ausgestelltes Token enthält sie nicht, und der Tenant-Governance-Dienst antwortet dann
        mit HTTP 403 ("Insufficient directory role"). Die Funktion liest den Claim lokal und vergleicht den
        Ausstellungszeitpunkt (iat) mit dem Beginn der Rolle. iat kann bis zu fünf Minuten vor der tatsächlichen
        Ausstellung liegen; ein Token gilt daher nur als nachweislich älter, wenn selbst iat plus fünf Minuten vor
        dem Beginn der Rolle liegt.
        Die Funktion erneuert die Anmeldung nicht selbst. Assert-RoleInAccessToken entscheidet bei jedem nachweislich
        vor der Rolle ausgestellten Token über genau einen Browser-Versuch mit temporär deaktiviertem WAM; mit
        -UseDeviceCode ist die explizite Alternative Gerätecode.
    .PARAMETER AssumeIssuedBeforeRole
        Gesetzt, wenn das Skript die Rolle soeben selbst aktiviert hat: Das Token stammt dann zwangsläufig aus der
        Zeit davor.
    .OUTPUTS
        PSCustomObject mit State und Message. State ist Present (Rolle im Token), Unknown (Claim nicht lesbar), Stale
        (Rolle fehlt und das Token wurde nachweislich vor der Rolle ausgestellt; Message enthält den vollständigen
        Text für den Abbruch) oder Missing (Rolle fehlt, die Ursache ist nicht nachweisbar; es wird nur gewarnt).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RoleName,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId,

        [AllowNull()]
        [object] $RoleStartUtc = $null,

        [AllowNull()]
        [object] $RoleEndUtc = $null,

        [switch] $AssumeIssuedBeforeRole
    )

    $script:TokenRoleCheck = $null
    $check = Get-RoleClaimStatus -RoleDefinitionId $RoleDefinitionId

    if ($check.State -eq 'Unknown') {
        Write-DiagnosticLog -Level WARN -Message (
            "RoleClaimCheck State=Unknown RoleDefinitionId=$RoleDefinitionId Limitation=$($check.Limitation)"
        )

        return [pscustomobject]@{ State = 'Unknown'; Message = '' }
    }

    $issuedUtc = ConvertFrom-UnixTimeSeconds -Value $check.Claims.iat
    $expiresUtc = ConvertFrom-UnixTimeSeconds -Value $check.Claims.exp
    $issued = Format-UtcAndLocalTime -Utc $issuedUtc
    $expires = Format-UtcAndLocalTime -Utc $expiresUtc
    $roleStart = Format-UtcAndLocalTime -Utc $RoleStartUtc

    if ($check.State -eq 'Present') {
        Write-DiagnosticLog -Message (
            "RoleClaimCheck State=Present RoleDefinitionId=$RoleDefinitionId Issued=$issued Expires=$expires " +
            "RoleStart=$roleStart"
        )
        Write-Log -Message "Das Zugriffstoken enthält die Rolle '$RoleName' (Claim wids)."

        return [pscustomobject]@{ State = 'Present'; Message = '' }
    }

    # Entra stellt iat bis zu fünf Minuten vor der tatsächlichen Ausstellung aus. Im Lab lag iat bei 16:03:09 UTC, die
    # erste Graph-Antwort kam um 16:08:10 UTC, und exp lag genau 24 Stunden nach 16:08. Nachweislich älter ist ein
    # Token daher erst, wenn selbst iat plus Zeitversatz vor dem Beginn der Rolle liegt. iat hat Sekundenauflösung;
    # der Beginn der Rolle wird auf die Sekunde abgerundet, damit kein Token zu Unrecht als älter gilt.
    $provablyStale = [bool] $AssumeIssuedBeforeRole

    if (-not $provablyStale -and $null -ne $issuedUtc -and $null -ne $RoleStartUtc) {
        $startUtc = ([DateTime] $RoleStartUtc).ToUniversalTime()
        $startSecond = $startUtc.AddTicks(-($startUtc.Ticks % [TimeSpan]::TicksPerSecond))
        $latestIssuedUtc = $issuedUtc.AddSeconds($script:TokenIssuedAtSkewSeconds)
        $provablyStale = $latestIssuedUtc -lt $startSecond
    }

    $state = if ($provablyStale) { 'Stale' } else { 'Missing' }
    Write-DiagnosticLog -Message (
        "RoleClaimCheck State=$state RoleDefinitionId=$RoleDefinitionId Issued=$issued Expires=$expires " +
        "RoleStart=$roleStart"
    )

    $tokenText = "Token ausgestellt $issued; Rolle aktiv ab $roleStart"
    $remedy = Get-StaleTokenRemedyText

    # Die Meldungen enthalten bewusst keine HTTP-Statuszahl, damit Get-GraphFailureMessage sie nicht als Graph-Fehler
    # behandelt und umschreibt.
    if ($provablyStale) {
        $summary = (
            "Das Zugriffstoken enthält die aktive Rolle '$RoleName' nicht, weil es vor der Rolle ausgestellt wurde " +
            "($tokenText)."
        )
        $script:TokenRoleCheck = [ordered]@{
            State    = 'Stale'
            RoleName = $RoleName
            Summary  = $summary
        }
        $message = (
            "Fresh token required for role '$RoleName': $tokenText. $remedy"
        )

        return [pscustomobject]@{ State = 'Stale'; Message = $message }
    }

    $summary = (
        "Das Zugriffstoken enthält die aktive Rolle '$RoleName' nicht (Token ausgestellt $issued, gültig bis " +
        "$expires)."
    )
    $script:TokenRoleCheck = [ordered]@{
        State    = 'Missing'
        RoleName = $RoleName
        Summary  = $summary
    }
    Write-Log -Level WARN -Message (
        "Die Rolle '$RoleName' ist in PIM aktiv, steht aber nicht im Zugriffstoken (Claim wids; $tokenText). Dass " +
        'das Token vor der Rolle ausgestellt wurde, lässt sich nicht nachweisen: Der Beginn der Rolle liegt nicht ' +
        'nach der Ausstellung, und bei einer Zuweisung über eine Gruppe ist er nicht der Zeitpunkt der Aktivierung. ' +
        'Mögliche Ursachen sind ein vom Windows-Anmeldebroker zwischengespeichertes älteres Token oder eine Rolle, ' +
        'die der Claim nicht ausweist. Das Skript fährt fort; maßgeblich ist die Antwort des Dienstes. Mit ' +
        "-Diagnostic werden wids und amr protokolliert. Lehnt der Dienst mit 'Insufficient directory role' ab: " +
        "$remedy $($script:StaleTokenPreventionHint)"
    )

    return [pscustomobject]@{ State = 'Missing'; Message = '' }
}

function Update-RoleAccessToken {
    <#
    .SYNOPSIS
        Meldet bei einem vor der aktiven Rolle ausgestellten Token brokerfrei erneut an und prüft das neue Token.
    .DESCRIPTION
        BrowserWithoutWam ist der einmalige automatische Versuch für jedes nachweislich ältere Token, unabhängig davon,
        wer die Rolle aktiviert hat. WAM wird temporär deaktiviert, sofern Set-MgGraphOption eine steuerbare Option
        anbietet, danach erfolgt die Anmeldung und die Prüfung von wids. Der ursprüngliche persistente WAM-Wert wird
        in finally wiederhergestellt. Da die Standard-ClientId WAM weiterhin verwenden kann, entscheidet allein der
        Token-Claim. DeviceCode bleibt explizit.
    .OUTPUTS
        PSCustomObject von Confirm-RoleInAccessToken.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [string] $ForbiddenTenantId = '',

        [Parameter(Mandatory)]
        [string[]] $ConnectScopes,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [Parameter(Mandatory)]
        [string] $Account,

        [Parameter(Mandatory)]
        [string] $RoleName,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId,

        [AllowNull()]
        [object] $RoleStartUtc = $null,

        [AllowNull()]
        [object] $RoleEndUtc = $null,

        [ValidateSet('BrowserWithoutWam', 'DeviceCode')]
        [string] $RenewalMode = 'DeviceCode'
    )

    $renewAction = {
        $connectParameters = @{
            TenantId                 = $TenantFqdn
            ExpectedTenantId         = $ExpectedTenantId
            Scopes                   = $ConnectScopes
            RequiredScopes           = $RequiredScopes
            ForbiddenTenantId        = $ForbiddenTenantId
            ExpectedAccount          = $Account
            ExpectedRoleDefinitionId = $RoleDefinitionId
        }
        $null = Connect-GovernanceTenant @connectParameters

        $tokenParameters = @{
            RoleName         = $RoleName
            RoleDefinitionId = $RoleDefinitionId
            RoleStartUtc     = $RoleStartUtc
            RoleEndUtc       = $RoleEndUtc
        }

        return Confirm-RoleInAccessToken @tokenParameters
    }

    if ($RenewalMode -eq 'DeviceCode') {
        Write-Log -Level WARN -Message (
            "Das Zugriffstoken stammt aus der Zeit vor der Rolle '$RoleName'. Eine explizit angeforderte " +
            'Gerätecode-Anmeldung wird erneut ausgeführt.'
        )
        return & $renewAction
    }

    Write-Log -Level WARN -Message (
        "Das Zugriffstoken stammt aus der Zeit vor der Rolle '$RoleName'. Versuche genau eine interaktive " +
        'Browser-Anmeldung mit temporär deaktiviertem WAM; die Wirkung wird über den Token-Claim verifiziert.'
    )
    Disconnect-GovernanceSession
    return Invoke-WithWamLoginDisabled -Action $renewAction
}

function Assert-RoleInAccessToken {
    <#
    .SYNOPSIS
        Stellt sicher, dass das Zugriffstoken die aktive Rolle enthält, oder bricht mit einer Anweisung ab.
    .DESCRIPTION
        Prüft das Token mit Confirm-RoleInAccessToken. Bei jedem nachweislich vor dem Rollenbeginn ausgestellten Token
        (unabhängig davon, wer die Rolle aktiviert hat) wird genau ein brokerfreier Browser-Versuch unternommen: WAM
        wird, sofern die installierte SDK-Version dies unterstützt, temporär deaktiviert und anschließend in finally
        wiederhergestellt. Mit -UseDeviceCode wird stattdessen die explizite Gerätecode-Neuanmeldung verwendet. Bleibt
        das Token stale, wird fresh-token-required ausgelöst. Fehlt die Rolle ohne Nachweis, wird nur gewarnt.
    .OUTPUTS
        String: Present, Missing oder Unknown.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [string] $ForbiddenTenantId = '',

        [Parameter(Mandatory)]
        [string[]] $ConnectScopes,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [Parameter(Mandatory)]
        [string] $Account,

        [Parameter(Mandatory)]
        [string] $RoleName,

        [Parameter(Mandatory)]
        [string] $RoleDefinitionId,

        [AllowNull()]
        [object] $RoleStartUtc = $null,

        [AllowNull()]
        [object] $RoleEndUtc = $null,

        [switch] $AssumeIssuedBeforeRole
    )

    $tokenParameters = @{
        RoleName               = $RoleName
        RoleDefinitionId       = $RoleDefinitionId
        RoleStartUtc           = $RoleStartUtc
        RoleEndUtc             = $RoleEndUtc
        AssumeIssuedBeforeRole = [bool] $AssumeIssuedBeforeRole
    }
    $tokenCheck = Confirm-RoleInAccessToken @tokenParameters

    $renewalMode = $null

    if ($tokenCheck.State -eq 'Stale') {
        $renewalMode = if ($script:UseDeviceCode) {
            'DeviceCode'
        }
        else {
            'BrowserWithoutWam'
        }
    }

    if ($null -ne $renewalMode) {
        $renewParameters = @{
            TenantFqdn        = $TenantFqdn
            ExpectedTenantId  = $ExpectedTenantId
            ForbiddenTenantId = $ForbiddenTenantId
            ConnectScopes     = $ConnectScopes
            RequiredScopes    = $RequiredScopes
            Account           = $Account
            RoleName          = $RoleName
            RoleDefinitionId  = $RoleDefinitionId
            RoleStartUtc      = $RoleStartUtc
            RoleEndUtc        = $RoleEndUtc
            RenewalMode       = $renewalMode
        }
        $tokenCheck = Update-RoleAccessToken @renewParameters

        if ($tokenCheck.State -ne 'Present') {
            $message = if ($tokenCheck.State -eq 'Stale' -and $tokenCheck.Message) {
                $tokenCheck.Message
            }
            else {
                "Fresh token required: The broker-free renewal did not prove that role '$RoleName' is in wids " +
                "(token state: $($tokenCheck.State)). Do not send Tenant-Governance requests with this token."
            }
            $exceptionParameters = @{
                Status  = $script:FreshTokenRequiredStatus
                Message = $message
            }
            throw (New-HandshakeStatusException @exceptionParameters)
        }
    }

    if ($tokenCheck.State -eq 'Stale') {
        $exceptionParameters = @{
            Status  = $script:FreshTokenRequiredStatus
            Message = $tokenCheck.Message
        }
        throw (New-HandshakeStatusException @exceptionParameters)
    }

    return $tokenCheck.State
}

function Assert-GovernanceRoleActive {
    <#
    .SYNOPSIS
        Stellt sicher, dass das angemeldete Konto eine aktive Governance-Rolle besitzt, und aktiviert sie bei
        vorhandener PIM-Berechtigung automatisch.
    .DESCRIPTION
        Ablauf (ausschließlich Microsoft Graph v1.0):
          1. Aktive Rolleninstanzen des angemeldeten Kontos prüfen. Ist eine erlaubte Rolle bereits aktiv, erfolgt
             kein Schreibzugriff.
          2. Sonst die aktivierbaren (eligible) PIM-Rolleninstanzen prüfen (direkt oder über Gruppe). Fehlt auch
             dort eine passende Rolle, bricht die Funktion mit einem klaren Fehler ab, da die nachfolgenden
             Handshake-Schritte ohne diese Rolle fehlschlagen würden.
          3. Ist eine Rolle aktivierbar, wird sie über Enable-GovernancePimRole (selfActivate) aktiviert und per
             Wait-GovernanceRoleActivation bestätigt.
          4. Aktive wie frisch aktivierte Rolle werden mit Assert-RoleInAccessToken gegen den wids-Claim des
             Zugriffstokens geprüft. Ein Token, das nachweislich vor der Rolle ausgestellt wurde (unabhängig davon,
             wer die Rolle aktiviert hat), enthält sie nicht. Dann erfolgt genau ein Browser-Versuch mit temporär
             deaktiviertem WAM; die ursprüngliche Option wird in finally wiederhergestellt. Mit -UseDeviceCode wird
             stattdessen einmalig per Gerätecode neu angemeldet. Bleibt das Token stale, wird fresh-token-required vor
             dem ersten Tenant-Governance-Aufruf gemeldet. Fehlt die Rolle im Claim, ohne dass das Token nachweislich
             älter ist, wird nur gewarnt. Nach einer Aktivierung wird $script:PostActivationSession hinterlegt:
             Invoke-Graph wartet dann bei einem unmittelbaren HTTP 403 auf die Rollenreplikation.
          5. Unter -WhatIf laufen die Leseprüfungen vollständig (fehlende Berechtigungen fallen sofort auf), der
             POST zur Rollenaktivierung wird jedoch übersprungen.
    .OUTPUTS
        PSCustomObject mit RoleName, RoleDefinitionId, PrincipalId, Activated, SkippedByWhatIf und TokenState
        (Present, Missing, Unknown oder leer, wenn keine Prüfung stattfand).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [string] $ForbiddenTenantId = '',

        [Parameter(Mandatory)]
        [string[]] $ConnectScopes,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [Parameter(Mandatory)]
        [string] $Account,

        [string[]] $RoleName = @($script:PrimaryGovernanceRoleName),

        [ValidateRange(15, 1440)]
        [int] $DurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    try {
        $principal = Get-SignedInPrincipalId
        $activeRole = Get-ActiveGovernanceRole -RoleName $RoleName
    }
    catch {
        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleName $RoleName[0] -DurationMinutes $DurationMinutes
        throw "Die Prüfung der aktiven PIM-Rollen in '$TenantFqdn' ist fehlgeschlagen: $failure"
    }

    if ($null -ne $activeRole) {
        $untilText = if ($activeRole.EndUtc) { " (gültig bis $(Format-UtcAndLocalTime -Utc $activeRole.EndUtc))" } else { '' }
        Write-Log -Message "Rolle '$($activeRole.RoleName)' ist in $TenantFqdn bereits aktiv$untilText."

        $tokenParameters = @{
            TenantFqdn        = $TenantFqdn
            ExpectedTenantId  = $ExpectedTenantId
            ForbiddenTenantId = $ForbiddenTenantId
            ConnectScopes     = $ConnectScopes
            RequiredScopes    = $RequiredScopes
            Account           = $Account
            RoleName          = $activeRole.RoleName
            RoleDefinitionId  = $activeRole.RoleDefinitionId
            RoleStartUtc      = $activeRole.StartUtc
            RoleEndUtc        = $activeRole.EndUtc
        }
        $tokenState = Assert-RoleInAccessToken @tokenParameters

        return [pscustomobject]@{
            RoleName         = $activeRole.RoleName
            RoleDefinitionId = $activeRole.RoleDefinitionId
            PrincipalId      = $principal.Id
            Activated        = $false
            SkippedByWhatIf  = $false
            TokenState       = $tokenState
        }
    }

    try {
        $eligibleRole = Get-EligibleGovernanceRole -RoleName $RoleName
    }
    catch {
        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleName $RoleName[0] -DurationMinutes $DurationMinutes
        throw "Die Prüfung der aktivierbaren PIM-Rollen in '$TenantFqdn' ist fehlgeschlagen: $failure"
    }

    if ($null -eq $eligibleRole) {
        $roleListText = "'" + ($RoleName -join "', '") + "'"
        throw (
            "Das Konto '$Account' besitzt im Tenant '$TenantFqdn' ($ExpectedTenantId) weder eine aktive noch " +
            "eine in PIM aktivierbare Zuweisung für die Rolle $roleListText. Ohne diese Rolle können die " +
            'Handshake-Operationen nicht ausgeführt werden.'
        )
    }

    $targetRoleName = $eligibleRole.RoleName
    $actionText = "PIM-Rolle aktivieren (Dauer: $DurationMinutes Minuten)"

    if (-not $PSCmdlet.ShouldProcess("$targetRoleName ($TenantFqdn)", $actionText)) {
        Write-Log -Message (
            "WhatIf: Die Rolle '$targetRoleName' ist in $TenantFqdn als eligible vorhanden und würde für " +
            "$DurationMinutes Minuten aktiviert."
        )

        return [pscustomobject]@{
            RoleName         = $targetRoleName
            RoleDefinitionId = $eligibleRole.RoleDefinitionId
            PrincipalId      = $principal.Id
            Activated        = $false
            SkippedByWhatIf  = $true
        }
    }

    Write-Log -Message (
        "Die Rolle '$targetRoleName' ist in $TenantFqdn noch nicht aktiv. Aktiviere sie über PIM für " +
        "$DurationMinutes Minuten..."
    )

    $enableParameters = @{
        PrincipalId      = $principal.Id
        RoleDefinitionId = $eligibleRole.RoleDefinitionId
        RoleName         = $targetRoleName
        DirectoryScopeId = $eligibleRole.DirectoryScopeId
        DurationMinutes  = $DurationMinutes
        Justification    = $Justification
        TicketNumber     = $TicketNumber
        TicketSystem     = $TicketSystem
    }
    $activation = Enable-GovernancePimRole @enableParameters

    $confirmed = Wait-GovernanceRoleActivation -RoleName $targetRoleName -TimeoutSeconds $ActivationTimeoutSeconds
    $provisionedUtc = [DateTime]::UtcNow

    if ($activation.AlreadyActive) {
        Write-Log -Message "Rolle '$targetRoleName' war in $TenantFqdn bereits aktiv."
    }
    else {
        $untilText = if ($confirmed.EndUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $confirmed.EndUtc)" } else { '' }
        Write-Log -Message "PIM-Rolle '$targetRoleName' in $TenantFqdn aktiviert (Status: $($activation.Status)$untilText)."
    }

    # Hat dieses Skript die Rolle soeben aktiviert, stammt das Token zwangsläufig aus der Zeit davor.
    $tokenParameters = @{
        TenantFqdn             = $TenantFqdn
        ExpectedTenantId       = $ExpectedTenantId
        ForbiddenTenantId      = $ForbiddenTenantId
        ConnectScopes          = $ConnectScopes
        RequiredScopes         = $RequiredScopes
        Account                = $Account
        RoleName               = $confirmed.RoleName
        RoleDefinitionId       = $confirmed.RoleDefinitionId
        RoleStartUtc           = $confirmed.StartUtc
        RoleEndUtc             = $confirmed.EndUtc
        AssumeIssuedBeforeRole = (-not $activation.AlreadyActive)
    }
    $tokenState = Assert-RoleInAccessToken @tokenParameters

    $script:PostActivationSession = [ordered]@{
        ActivatedUtc                    = [DateTime]::UtcNow
        ProvisionedUtc                  = $provisionedUtc
        TenantFqdn                      = $TenantFqdn
        ExpectedTenantId                = $ExpectedTenantId
        ForbiddenTenantId               = $ForbiddenTenantId
        ConnectScopes                   = @($ConnectScopes)
        RequiredScopes                  = @($RequiredScopes)
        Account                         = $Account
        # Nur bei nicht lesbarem Claim bleibt die einmalige Tokenerneuerung bei HTTP 403 erlaubt.
        TokenRefreshed                  = ($tokenState -ne 'Unknown')
        PropagationSeconds              = 60
        RoleName                        = $confirmed.RoleName
        RoleDefinitionId                = $confirmed.RoleDefinitionId
        ActivationRequestId             = $activation.RequestId
        FirstTenantGovernanceSuccessUtc = $null
    }

    Write-DiagnosticLog -Message (
        "PimActivationConfirmed RoleName=$($confirmed.RoleName) RoleDefinitionId=$($confirmed.RoleDefinitionId) " +
        "RequestId=$($activation.RequestId) ProvisionedUtc=$($provisionedUtc.ToString('o')) TokenState=$tokenState"
    )

    return [pscustomobject]@{
        RoleName         = $confirmed.RoleName
        RoleDefinitionId = $confirmed.RoleDefinitionId
        PrincipalId      = $principal.Id
        Activated        = (-not $activation.AlreadyActive)
        SkippedByWhatIf  = $false
        TokenState       = $tokenState
    }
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
        der Berechtigung TenantGovernance-Setting.ReadWrite.All).
    #>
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
        Administrator' ist nötig; ein HTTP 403 weist auf eine fehlende oder nicht aktivierte Rolle hin.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId
    )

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
        Nach Ablauf von -TimeoutSeconds ohne gültige Einladung wird $null geliefert.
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
# Laufzustand (JSON-Dateien) und Member-Terminal
# ---------------------------------------------------------------------------

function Get-RunBaseDirectory {
    <#
    .SYNOPSIS
        Liefert das Basisverzeichnis der Laufordner: %LOCALAPPDATA%\GovernanceHandshake.
    #>
    $localAppData = $env:LOCALAPPDATA

    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
    }

    return Join-Path -Path $localAppData -ChildPath 'GovernanceHandshake'
}

function Test-RunDirectoryPath {
    <#
    .SYNOPSIS
        Prüft, ob ein Pfad ein Laufordner <Basisverzeichnis>\<RunId> ist (Schutz vor fremden Pfaden beim
        Schreiben und Löschen).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RunDirectory,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    $separators = [char[]] @([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $fullPath = [System.IO.Path]::GetFullPath($RunDirectory).TrimEnd($separators)
    $basePath = [System.IO.Path]::GetFullPath((Get-RunBaseDirectory)).TrimEnd($separators)
    $parent = [System.IO.Path]::GetDirectoryName($fullPath)
    $leaf = [System.IO.Path]::GetFileName($fullPath)

    return ($leaf -eq $RunId) -and ($parent -eq $basePath)
}

function New-RunDirectory {
    <#
    .SYNOPSIS
        Legt den Laufordner <Basisverzeichnis>\<RunId> an und liefert seinen Pfad.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RunId
    )

    $path = Join-Path -Path (Get-RunBaseDirectory) -ChildPath $RunId
    $null = [System.IO.Directory]::CreateDirectory($path)

    return $path
}

function Remove-RunDirectory {
    <#
    .SYNOPSIS
        Löscht den Laufordner samt Inhalt, aber nur, wenn der Pfad ein gültiger Laufordner ist.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RunDirectory,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    if (-not (Test-RunDirectoryPath -RunDirectory $RunDirectory -RunId $RunId)) {
        Write-Log -Level WARN -Message "Der Pfad ist kein Laufordner und wird nicht gelöscht: $RunDirectory"
        return
    }

    try {
        if ([System.IO.Directory]::Exists($RunDirectory)) {
            [System.IO.Directory]::Delete($RunDirectory, $true)
        }
    }
    catch {
        Write-Log -Level WARN -Message "Der Laufordner konnte nicht gelöscht werden: $RunDirectory ($($_.Exception.Message))"
    }
}

function Write-JsonAtomic {
    <#
    .SYNOPSIS
        Schreibt ein Objekt atomar als JSON (UTF-8 ohne BOM): zuerst in eine Temp-Datei im Zielverzeichnis,
        dann Move mit Überschreiben.
    .DESCRIPTION
        Der andere Prozess sieht so nie eine halb geschriebene Datei. Kurze Sperren der Zieldatei werden mit bis
        zu fünf Versuchen abgefangen; andere Fehler werden sofort weitergegeben.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [object] $InputObject
    )

    $content = ConvertTo-Json -InputObject $InputObject -Depth 10
    $directory = [System.IO.Path]::GetDirectoryName($Path)
    $encoding = [System.Text.UTF8Encoding]::new($false)
    $maximumAttempts = 5

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        $temporaryPath = Join-Path $directory ('.gov-handshake-' + [Guid]::NewGuid().ToString('N') + '.tmp')

        try {
            [System.IO.File]::WriteAllText($temporaryPath, $content, $encoding)
            [System.IO.File]::Move($temporaryPath, $Path, $true)
            Write-DiagnosticLog -Message (
                "JsonWrite Path=$Path Attempt=$attempt/$maximumAttempts Result=Success Bytes=$(
                    $encoding.GetByteCount($content)
                )"
            )
            return
        }
        catch {
            # .NET-Methodenaufrufe liefern die eigentliche Ausnahme als InnerException.
            $cause = if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }
            $transient = ($cause -is [System.IO.IOException]) -or ($cause -is [System.UnauthorizedAccessException])

            if (-not $transient -or $attempt -eq $maximumAttempts) {
                throw
            }

            Start-Sleep -Milliseconds (200 * $attempt)
        }
        finally {
            if ([System.IO.File]::Exists($temporaryPath)) {
                [System.IO.File]::Delete($temporaryPath)
            }
        }
    }
}

function Read-JsonFile {
    <#
    .SYNOPSIS
        Liest eine JSON-Datei; fehlt sie oder ist sie ungültig, $null.
    .DESCRIPTION
        Die Datei wird mit FileShare ReadWrite und Delete geöffnet, damit das atomare Ersetzen durch den anderen
        Prozess nicht blockiert wird.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not [System.IO.File]::Exists($Path)) {
        return $null
    }

    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete

    try {
        $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)

        try {
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.UTF8Encoding]::new($false))
            $text = $reader.ReadToEnd()
        }
        finally {
            $stream.Dispose()
        }

        return ConvertFrom-Json -InputObject $text -ErrorAction Stop
    }
    catch {
        Write-Verbose "Die Datei konnte nicht gelesen werden ($Path): $($_.Exception.Message)"
        return $null
    }
}

function Read-RunJson {
    <#
    .SYNOPSIS
        Liest eine JSON-Datei des Laufs; Dateien mit abweichender runId werden ignoriert ($null).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    $content = Read-JsonFile -Path $Path

    if ($null -eq $content) {
        return $null
    }

    $fileRunId = [string] (Get-SafeProperty -InputObject $content -Name 'runId')

    if ($fileRunId -ne $RunId) {
        Write-Verbose "Die Datei wird ignoriert, ihre runId ($fileRunId) weicht ab: $Path"
        return $null
    }

    return $content
}

function Read-JsonWait {
    <#
    .SYNOPSIS
        Wartet auf eine JSON-Datei mit passender runId, die eine Bedingung erfüllt.
    .DESCRIPTION
        Liest die Datei alle -PollIntervalSeconds Sekunden. Dateien mit abweichender runId (etwa Reste eines
        anderen Laufs) werden ignoriert. Das Warten endet, wenn die Bedingung erfüllt ist, der übergebene Prozess
        beendet wurde oder die Zeit abgelaufen ist. Bei beendetem Prozess wird die Datei vorher ein letztes Mal
        gelesen, da der Prozess seinen Status unmittelbar vor dem Ende geschrieben haben kann.
    .PARAMETER Condition
        Optional. Skriptblock, der das gelesene Objekt als Parameter erhält und $true liefert, wenn das Warten
        enden soll. Standard: jede gültige Datei.
    .PARAMETER Process
        Optional. Prozessobjekt des Partners; ein beendeter Prozess beendet das Warten.
    .OUTPUTS
        PSCustomObject mit Outcome (Found, ProcessExited, Timeout) und Data (zuletzt gelesenes gültiges Objekt
        oder $null).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $RunId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [scriptblock] $Condition = { param($Data) $true },

        [AllowNull()]
        [object] $Process = $null,

        [int] $PollIntervalSeconds = 3
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $last = $null

    while ($true) {
        $data = Read-RunJson -Path $Path -RunId $RunId

        if ($null -ne $data) {
            $last = $data

            if (& $Condition $data) {
                return [pscustomobject]@{ Outcome = 'Found'; Data = $data }
            }
        }

        if ($null -ne $Process -and $Process.HasExited) {
            $data = Read-RunJson -Path $Path -RunId $RunId

            if ($null -ne $data) {
                $last = $data

                if (& $Condition $data) {
                    return [pscustomobject]@{ Outcome = 'Found'; Data = $data }
                }
            }

            return [pscustomobject]@{ Outcome = 'ProcessExited'; Data = $last }
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalMilliseconds

        if ($remaining -le 0) {
            return [pscustomobject]@{ Outcome = 'Timeout'; Data = $last }
        }

        Start-Sleep -Milliseconds ([int] [Math]::Min($PollIntervalSeconds * 1000, [Math]::Ceiling($remaining)))
    }
}

function New-MemberStatus {
    <#
    .SYNOPSIS
        Erzeugt den Statusdatensatz des Member-Terminals mit allen Feldern von member-status.json.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RunId
    )

    return [ordered]@{
        runId              = $RunId
        updatedUtc         = $null
        status             = 'started'
        memberTenantId     = $null
        memberTenantName   = $null
        roleActivated      = $false
        invitationId       = $null
        expirationDateTime = $null
        invitationReused   = $false
        error              = $null
    }
}

function Save-MemberStatus {
    <#
    .SYNOPSIS
        Setzt updatedUtc und schreibt den Statusdatensatz atomar nach member-status.json.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $State,

        [Parameter(Mandatory)]
        [string] $Path
    )

    $State['updatedUtc'] = [DateTime]::UtcNow.ToString('o')
    Write-DiagnosticLog -Message (
        "MemberStateTransition Path=$Path Status=$($State['status']) UpdatedUtc=$($State['updatedUtc'])"
    )
    Write-JsonAtomic -Path $Path -InputObject $State
}

function Get-MemberTerminalArgument {
    <#
    .SYNOPSIS
        Baut die Argumentliste für das Member-Terminal.
    .DESCRIPTION
        Pfade stehen in Anführungszeichen, weil Start-Process die Argumente ohne Quoting zusammenfügt und Pfade
        Leerzeichen enthalten können. Die wirksame Ausführungsrichtlinie des Master-Prozesses wird übernommen,
        damit das Skript im neuen Prozess unter derselben Richtlinie läuft. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ScriptPath,

        [Parameter(Mandatory)]
        [string] $RunDirectory,

        [Parameter(Mandatory)]
        [string] $RunId,

        [string] $LogPath = '',

        [switch] $Diagnostic
    )

    $separators = [char[]] @([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('-NoProfile')

    $executionPolicy = [string] (Get-ExecutionPolicy)

    if (-not [string]::IsNullOrWhiteSpace($executionPolicy) -and $executionPolicy -ne 'Undefined') {
        $arguments.Add('-ExecutionPolicy')
        $arguments.Add($executionPolicy)
    }

    $arguments.Add('-File')
    $arguments.Add('"{0}"' -f $ScriptPath)
    $arguments.Add('-Phase')
    $arguments.Add('Member')
    $arguments.Add('-RunDirectory')
    $arguments.Add('"{0}"' -f $RunDirectory.TrimEnd($separators))
    $arguments.Add('-RunId')
    $arguments.Add($RunId)

    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $arguments.Add('-LogPath')
        $arguments.Add('"{0}"' -f $LogPath)
    }

    if ($Diagnostic) {
        $arguments.Add('-Diagnostic')
    }

    return $arguments.ToArray()
}

function Start-MemberTerminal {
    <#
    .SYNOPSIS
        Startet das Member-Terminal als sichtbares PowerShell-Fenster (ohne -Wait) und liefert das Prozessobjekt.
    .DESCRIPTION
        Verwendet dieselbe PowerShell-Programmdatei wie der Master-Prozess, damit keine andere PowerShell-Version
        startet. Das Fenster bleibt sichtbar, weil die interaktive Anmeldung es braucht.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ScriptPath,

        [Parameter(Mandatory)]
        [string] $RunDirectory,

        [Parameter(Mandatory)]
        [string] $RunId,

        [string] $LogPath = '',

        [switch] $Diagnostic
    )

    $shellPath = (Get-Process -Id $PID).Path

    if ([string]::IsNullOrWhiteSpace($shellPath)) {
        $shellPath = 'pwsh'
    }

    $argumentParameters = @{
        ScriptPath   = $ScriptPath
        RunDirectory = $RunDirectory
        RunId        = $RunId
        LogPath      = $LogPath
        Diagnostic   = $Diagnostic
    }
    $startParameters = @{
        FilePath     = $shellPath
        ArgumentList = @(Get-MemberTerminalArgument @argumentParameters)
        WindowStyle  = 'Normal'
        PassThru     = $true
    }

    $workingDirectory = [string] $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    Write-DiagnosticLog -Message (
        "MemberLaunch BeforeStart Executable=$shellPath Arguments='$(
            [string[]] @($startParameters.ArgumentList) -join ' '
        )' WorkingDirectory=$workingDirectory"
    )
    $process = Start-Process @startParameters

    if ($Diagnostic -or $script:DiagnosticEnabled) {
        Start-Sleep -Seconds 2
        $process.Refresh()
        $hasExited = [bool] $process.HasExited
        $exitCode = if ($hasExited) { [string] $process.ExitCode } else { '' }
        Write-DiagnosticLog -Message (
            "MemberLaunch AfterStart Pid=$($process.Id) HasExitedAfter2Seconds=$hasExited ExitCode=$exitCode"
        )
    }

    return $process
}

function Stop-GovernanceProcess {
    <#
    .SYNOPSIS
        Beendet das Member-Terminal, falls es noch läuft (nur nach einer Zeitüberschreitung des Masters).
    #>
    param(
        [AllowNull()]
        [object] $Process
    )

    if ($null -eq $Process) {
        return
    }

    try {
        if (-not $Process.HasExited) {
            Stop-Process -Id $Process.Id -Force -ErrorAction Stop
        }
    }
    catch {
        Write-Log -Level WARN -Message "Das Member-Terminal (PID $($Process.Id)) konnte nicht beendet werden: $($_.Exception.Message)"
    }
}

function Wait-ForEnter {
    <#
    .SYNOPSIS
        Wartet auf die Eingabetaste, damit das Member-Fenster lesbar bleibt; ein geschlossener Eingabekanal
        beendet das Warten.
    #>
    param(
        [string] $Prompt = 'Drücken Sie die Eingabetaste, um dieses Fenster zu schließen'
    )

    try {
        $null = Read-Host -Prompt $Prompt
    }
    catch {
        Write-Verbose "Die Eingabe konnte nicht gelesen werden: $($_.Exception.Message)"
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

function New-MemberResult {
    <#
    .SYNOPSIS
        Erzeugt das Ergebnisobjekt je Member; die Standardansicht zeigt Member, Status, InvitationId und Duration.
    .DESCRIPTION
        Status: Invited (Einladung im Master bestätigt), Ready (Modus reconciliation, Anmeldung bestätigt),
        FreshTokenRequired, Failed oder Planned (nur -WhatIf).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [string] $Mode = '',

        [Parameter(Mandatory)]
        [ValidateSet('Invited', 'Ready', 'FreshTokenRequired', 'Failed', 'Planned')]
        [string] $Status,

        [string] $InvitationId = '',

        [bool] $InvitationReused = $false,

        [timespan] $Duration = [timespan]::Zero,

        [string] $Message = ''
    )

    $result = [pscustomobject]@{
        Member           = $Member
        Status           = $Status
        InvitationId     = $InvitationId
        Duration         = $Duration.ToString('hh\:mm\:ss')
        Mode             = $Mode
        InvitationReused = $InvitationReused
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

function Get-MemberPlan {
    <#
    .SYNOPSIS
        Bereitet einen Member vor (nur lesend): Tenant-ID auflösen und den Modus bestimmen.
    .DESCRIPTION
        Der Modus ist onboarding, wenn keine aktive, vom Administrator genehmigte Beziehung zwischen Master und
        Member besteht, sonst reconciliation. Fehler werden nicht ausgelöst, sondern in der Eigenschaft Error
        zurückgegeben, damit der Stapel mit dem nächsten Member weiterläuft.
    .OUTPUTS
        PSCustomObject mit MemberFqdn, MemberTenantId, Mode, MasterTenantName und Error.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    $plan = [pscustomobject]@{
        MemberFqdn       = $MemberFqdn
        MemberTenantId   = $null
        Mode             = $null
        MasterTenantName = $null
        Error            = $null
    }

    $memberTenantId = Resolve-TenantId -Tenant $MemberFqdn

    if (-not $memberTenantId) {
        Write-DiagnosticLog -Message (
            "ModeDetection MemberFqdn=$MemberFqdn MasterTenantId=$MasterTenantId " +
            'MemberTenantId=unresolved Decision=failed'
        )
        $plan.Error = (
            "Die Tenant-ID zu '$MemberFqdn' konnte nicht ermittelt werden (FQDN prüfen oder " +
            'login.microsoftonline.com nicht erreichbar).'
        )
        return $plan
    }

    if ($memberTenantId -eq $MasterTenantId) {
        $plan.Error = 'Der Member-Tenant entspricht dem Master-Tenant; ein Tenant kann sich nicht selbst verwalten.'
        return $plan
    }

    $plan.MemberTenantId = $memberTenantId
    Write-DiagnosticLog -Message (
        "ModeDetectionResolved MemberFqdn=$MemberFqdn MasterTenantId=$MasterTenantId " +
        "MemberTenantId=$memberTenantId"
    )

    try {
        $relationshipParameters = @{
            GovernedTenantId  = $memberTenantId
            GoverningTenantId = $MasterTenantId
        }
        $allRelationships = @(Get-GovernanceRelationship @relationshipParameters)
        $activeRelationships = @(
            $allRelationships | Where-Object {
                [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active'
            }
        )
        $adminApprovedRelationships = @(
            $activeRelationships | Where-Object {
                [string] (Get-SafeProperty -InputObject $_ -Name 'createdType') -ne 'addOnTenant'
            }
        )
        $policyApprovedRelationships = @(
            $adminApprovedRelationships | Where-Object {
                $snapshot = Get-SafeProperty -InputObject $_ -Name 'policySnapshot'
                [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId') -ne 'default'
            }
        )
        $relationships = @(
            $allRelationships | Where-Object { Test-ManagedRelationship -Relationship $_ }
        )
        Write-DiagnosticLog -Message (
            "ModeDetectionRelationships MemberTenantId=$memberTenantId Total=$($allRelationships.Count) " +
            "AfterStatusActive=$($activeRelationships.Count) " +
            "AfterCreatedTypeNotAddOnTenant=$($adminApprovedRelationships.Count) " +
            "AfterPolicyIdNotDefault=$($policyApprovedRelationships.Count) ManagedActiveCount=$($relationships.Count)"
        )
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        Write-DiagnosticLog -Level ERROR -Message (
            "ModeDetection MemberTenantId=$memberTenantId Decision=failed Error=$(
                Protect-SensitiveText -Value $failure
            )"
        )
        $plan.Error = (
            'Die Beziehungen konnten im Master nicht gelesen werden (Abfrage mit dem Master-Token; der ' +
            "Member-Tenant ist hier nur ein Filterwert, die Anmeldung am Member folgt erst danach): $failure"
        )
        return $plan
    }

    if ($relationships.Count -gt 0) {
        $plan.Mode = 'reconciliation'
        $plan.MasterTenantName = [string] (Get-SafeProperty -InputObject $relationships[0] -Name 'governingTenantName')
    }
    else {
        $plan.Mode = 'onboarding'
    }
    Write-DiagnosticLog -Message (
        "ModeDetectionDecision MemberTenantId=$memberTenantId Mode=$($plan.Mode) " +
        "ManagedActiveCount=$($relationships.Count)"
    )

    return $plan
}

function Invoke-MemberHandshake {
    <#
    .SYNOPSIS
        Bedient einen Member: Laufordner, Member-Terminal, Warten auf den Status, Bestätigung in Graph, Aufräumen.
    .DESCRIPTION
        Je Member gilt eine neue RunId und ein eigener Laufordner. Ein geschlossenes Fenster, eine Zeitüberschreitung
        oder ein Fehler machen nur diesen Member zu Failed; der Stapel läuft weiter. Nach einer Zeitüberschreitung
        wird das Member-Terminal beendet, damit es später keine Einladung mehr erzeugt. Nach einem gemeldeten
        Fehler bleibt das Fenster offen, damit die Meldung lesbar bleibt. Der Laufordner wird immer gelöscht.
        Mit -WhatIf werden weder Ordner noch Terminal angelegt.
    .OUTPUTS
        Ergebnisobjekt von New-MemberResult.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MasterTenantFqdn,

        [ValidateRange(15, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [Parameter(Mandatory)]
        [string] $ScriptPath,

        [string] $LogPath = '',

        [int] $PollIntervalSeconds = 3
    )

    $memberFqdn = [string] $Plan.MemberFqdn
    $mode = [string] $Plan.Mode
    $memberTenantId = [string] $Plan.MemberTenantId
    $base = @{ Member = $memberFqdn; Mode = $mode }

    if ($mode -eq 'onboarding') {
        $action = 'Member-Terminal starten und Governance-Einladung senden'
    }
    else {
        $action = 'Member-Terminal starten (Anmeldung für die spätere Annahme)'
    }

    if (-not $PSCmdlet.ShouldProcess($memberFqdn, $action)) {
        return New-MemberResult @base -Status 'Planned' -Message "WhatIf: $action (Modus $mode)."
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $runId = [Guid]::NewGuid().ToString()
    $runDirectory = $null

    try {
        $runDirectory = New-RunDirectory -RunId $runId

        $contextData = [ordered]@{
            runId                         = $runId
            createdUtc                    = [DateTime]::UtcNow.ToString('o')
            masterTenantId                = $MasterTenantId
            masterTenantFqdn              = $MasterTenantFqdn
            masterTenantName              = $Plan.MasterTenantName
            governedTenantFqdn            = $memberFqdn
            governedTenantId              = $memberTenantId
            mode                          = $mode
            roleActivationDurationMinutes = $RoleActivationDurationMinutes
            roleActivationJustification   = $RoleActivationJustification
            roleActivationTicketNumber    = $RoleActivationTicketNumber
            roleActivationTicketSystem    = $RoleActivationTicketSystem
            useDeviceCode                 = [bool] $script:UseDeviceCode
        }
        Write-JsonAtomic -Path (Join-Path $runDirectory 'master-context.json') -InputObject $contextData

        $terminalParameters = @{
            ScriptPath   = $ScriptPath
            RunDirectory = $runDirectory
            RunId        = $runId
            LogPath      = $LogPath
            Diagnostic   = $script:DiagnosticEnabled
        }
        $process = Start-MemberTerminal @terminalParameters
        $signInHint = if ($script:UseDeviceCode) { 'Bitte dort den angezeigten Gerätecode eingeben.' } else { 'Bitte dort anmelden.' }
        Write-Log -Message "${memberFqdn}: Member-Terminal gestartet (PID $($process.Id)). $signInHint"

        if ($mode -eq 'onboarding') {
            $expectedStatus = @('invited', 'fresh-token-required', 'failed')
        }
        else {
            $expectedStatus = @('started', 'fresh-token-required', 'failed')
        }

        $waitParameters = @{
            Path                = Join-Path $runDirectory 'member-status.json'
            RunId               = $runId
            TimeoutSeconds      = $TimeoutSeconds
            PollIntervalSeconds = $PollIntervalSeconds
            Process             = $process
            Condition           = {
                param($Data)
                (Get-SafeProperty -InputObject $Data -Name 'status') -in $expectedStatus
            }.GetNewClosure()
        }
        $wait = Read-JsonWait @waitParameters
        $lastStatus = [string] (Get-SafeProperty -InputObject $wait.Data -Name 'status')

        if ($wait.Outcome -eq 'Timeout') {
            Stop-GovernanceProcess -Process $process
            $message = (
                "Zeitüberschreitung: Das Member-Terminal hat nach $TimeoutSeconds Sekunden nicht den erwarteten " +
                "Status gemeldet (letzter Status: '$lastStatus'). Das Member-Terminal wurde beendet."
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $message"
            return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
        }

        if ($wait.Outcome -eq 'ProcessExited') {
            $message = (
                'Das Member-Terminal wurde beendet, ohne den erwarteten Status zu melden ' +
                "(Fenster geschlossen oder Abbruch; letzter Status: '$lastStatus'). Zeigte das Fenster keinen " +
                'Fehler, hat die Anmeldeseite die Anmeldung vermutlich blockiert (etwa "Genehmigung erforderlich": ' +
                'Die Administratoreinwilligung im Member-Tenant fehlt). Mit -Diagnostic steht der Ablauf im ' +
                'Member-Transkript.'
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $message"
            return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
        }

        if ($lastStatus -eq 'failed') {
            $message = [string] (Get-SafeProperty -InputObject $wait.Data -Name 'error')

            if (-not $message) {
                $message = 'Das Member-Terminal meldet einen Fehler ohne Text.'
            }

            Write-Log -Level WARN -Message "${memberFqdn}: Fehler im Member-Terminal: $message"
            return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
        }

        if ($lastStatus -eq $script:FreshTokenRequiredStatus) {
            $message = [string] (Get-SafeProperty -InputObject $wait.Data -Name 'error')

            if (-not $message) {
                $message = 'The Member requires a fresh broker-free token.'
            }

            Write-Log -Level WARN -Message "${memberFqdn}: Fresh token required: $message"
            return New-MemberResult @base -Status 'FreshTokenRequired' -Duration $stopwatch.Elapsed -Message $message
        }

        $reportedTenantId = [string] (Get-SafeProperty -InputObject $wait.Data -Name 'memberTenantId')

        if ($reportedTenantId -and $reportedTenantId -ne $memberTenantId) {
            $message = "Das Member-Terminal ist im Tenant $reportedTenantId angemeldet; erwartet wird $memberTenantId."
            Write-Log -Level WARN -Message "${memberFqdn}: $message"
            return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
        }

        if ($mode -eq 'reconciliation') {
            $message = 'Anmeldung im Member bestätigt (keine Einladung nötig); die Annahme folgt in Phase 2.'
            Write-Log -Message "${memberFqdn}: $message"
            return New-MemberResult @base -Status 'Ready' -Duration $stopwatch.Elapsed -Message $message
        }

        # Die Datei ist nur ein Signal; maßgeblich ist, was Graph im Master zeigt.
        $confirmParameters = @{
            MasterTenantId       = $MasterTenantId
            MemberTenantId       = $memberTenantId
            ExpectedInvitationId = [string] (Get-SafeProperty -InputObject $wait.Data -Name 'invitationId')
            TimeoutSeconds       = $TimeoutSeconds
        }
        $invitation = Confirm-GovernanceInvitation @confirmParameters

        if ($null -eq $invitation) {
            $message = (
                "Propagation-Timeout: Die Einladung ist nach $TimeoutSeconds Sekunden im Master nicht sichtbar. " +
                'Es wird kein Request erzeugt.'
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $message"
            return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
        }

        $reused = [bool] (Get-SafeProperty -InputObject $wait.Data -Name 'invitationReused' -Default $false)
        $expires = if ($invitation.ExpirationUtc) { $invitation.ExpirationUtc.ToString('o') } else { 'unbekannt' }
        $message = 'Einladung im Master bestätigt; der Request folgt in Phase 2.'
        Write-Log -Message "${memberFqdn}: Einladung $($invitation.Id) im Master bestätigt (gültig bis $expires, wiederverwendet: $reused)."

        return New-MemberResult @base -Status 'Invited' -InvitationId $invitation.Id -InvitationReused $reused -Duration $stopwatch.Elapsed -Message $message
    }
    catch {
        $message = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        Write-Log -Level WARN -Message "${memberFqdn}: $message"
        return New-MemberResult @base -Status 'Failed' -Duration $stopwatch.Elapsed -Message $message
    }
    finally {
        if ($runDirectory) {
            if ($script:DiagnosticEnabled) {
                $transcriptPath = Join-Path -Path $runDirectory -ChildPath 'member-transcript.txt'
                Write-DiagnosticLog -Message "DiagnosticRunDirectory Retained Path=$runDirectory"
                Write-Log -Message "Diagnose-Laufordner bleibt erhalten: $runDirectory"
                Write-Log -Message "Member-Transkriptpfad: $transcriptPath"
            }
            else {
                Remove-RunDirectory -RunDirectory $runDirectory -RunId $runId
            }
        }
    }
}

function Invoke-MasterPhase {
    <#
    .SYNOPSIS
        Master-Terminal: Anmeldung, PIM-Rollenaktivierung, Vorbereitung aller Member, danach je Member der Handshake.
    .DESCRIPTION
        Ablauf: Parameter prüfen, am Master anmelden, Kontext prüfen, Governance-Rolle prüfen und falls nötig per
        PIM aktivieren (Abbruch, wenn weder aktiv noch aktivierbar), je Member Tenant-ID und Modus bestimmen (nur
        lesend), bei Bedarf die Einladungseinstellung prüfen (Abbruch vor dem ersten Member-Terminal) und dann je
        Member Invoke-MemberHandshake aufrufen. Die lesenden Schritte laufen für alle Member vor der ersten
        interaktiven Member-Anmeldung, damit Tippfehler, fehlende Rollen und eine deaktivierte Einstellung sofort
        auffallen. Die Master-Sitzung wird am Ende beendet.
    .OUTPUTS
        Je Member ein Ergebnisobjekt (New-MemberResult).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string[]] $GovernedTenantFqdn,

        [ValidateRange(15, 1440)]
        [int] $RoleActivationDurationMinutes = $script:DefaultActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [ValidateRange(1, 240)]
        [int] $TimeoutMinutes = 10,

        [Parameter(Mandatory)]
        [string] $ScriptPath,

        [int] $PollIntervalSeconds = 3
    )

    foreach ($identifier in (@($GoverningTenantFqdn) + @($GovernedTenantFqdn))) {
        if (-not (Test-TenantIdentifier -Value $identifier)) {
            throw "Ungültiger Tenant-Bezeichner '$identifier'; erwartet wird ein FQDN oder eine Tenant-GUID."
        }
    }

    $expectedMasterId = Resolve-TenantId -Tenant $GoverningTenantFqdn

    if (-not $expectedMasterId) {
        throw (
            "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
            '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
        )
    }

    $timeoutSeconds = $TimeoutMinutes * 60
    $results = [System.Collections.Generic.List[object]]::new()

    try {
        $scopes = @($script:MasterRequiredScopes)
        Write-Log -Message "Melde am Master $GoverningTenantFqdn an. Angefordert: $($scopes -join ', ')"
        $connectParameters = @{
            TenantId         = $GoverningTenantFqdn
            ExpectedTenantId = $expectedMasterId
            Scopes           = $scopes
            RequiredScopes   = $script:MasterRequiredScopes
        }
        $session = Connect-GovernanceTenant @connectParameters
        $masterTenantId = $session.TenantId

        $roleParameters = @{
            TenantFqdn               = $GoverningTenantFqdn
            ExpectedTenantId         = $masterTenantId
            ConnectScopes            = $scopes
            RequiredScopes           = $script:MasterRequiredScopes
            Account                  = $session.Account
            RoleName                 = $script:GovernanceRoleNames
            DurationMinutes          = $RoleActivationDurationMinutes
            Justification            = $RoleActivationJustification
            TicketNumber             = $RoleActivationTicketNumber
            TicketSystem             = $RoleActivationTicketSystem
            ActivationTimeoutSeconds = [Math]::Min(120, $timeoutSeconds)
        }
        $null = Assert-GovernanceRoleActive @roleParameters

        $plans = [System.Collections.Generic.List[object]]::new()

        foreach ($memberFqdn in $GovernedTenantFqdn) {
            $plan = Get-MemberPlan -MemberFqdn $memberFqdn -MasterTenantId $masterTenantId

            if ($plan.Error) {
                Write-Log -Level WARN -Message "${memberFqdn}: $($plan.Error)"
            }
            else {
                Write-Log -Message "${memberFqdn}: Tenant-ID $($plan.MemberTenantId), Modus $($plan.Mode)."
            }

            $plans.Add($plan)
        }

        $onboardingPlans = @($plans | Where-Object { -not $_.Error -and $_.Mode -eq 'onboarding' })

        if ($onboardingPlans.Count -gt 0) {
            Assert-InvitationsEnabled
        }

        foreach ($plan in $plans) {
            if ($plan.Error) {
                $failedParameters = @{
                    Member  = [string] $plan.MemberFqdn
                    Mode    = [string] $plan.Mode
                    Status  = 'Failed'
                    Message = [string] $plan.Error
                }
                $results.Add((New-MemberResult @failedParameters))
                continue
            }

            $handshakeParameters = @{
                Plan                          = $plan
                MasterTenantId                = $masterTenantId
                MasterTenantFqdn              = $GoverningTenantFqdn
                RoleActivationDurationMinutes = $RoleActivationDurationMinutes
                RoleActivationJustification   = $RoleActivationJustification
                RoleActivationTicketNumber    = $RoleActivationTicketNumber
                RoleActivationTicketSystem    = $RoleActivationTicketSystem
                TimeoutSeconds                = $timeoutSeconds
                ScriptPath                    = $ScriptPath
                LogPath                       = $script:LogFilePath
                PollIntervalSeconds           = $PollIntervalSeconds
            }
            $results.Add((Invoke-MemberHandshake @handshakeParameters))
        }
    }
    finally {
        Disconnect-GovernanceSession
    }

    $summary = @(
        $results | Group-Object -Property Status | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }
    ) -join ', '
    Write-Log -Message "Phase 1 abgeschlossen: $summary. Phase 2 (Request und Annahme) ist nicht umgesetzt."

    return $results.ToArray()
}

function Invoke-MemberPhase {
    <#
    .SYNOPSIS
        Member-Terminal: Anmeldung, PIM-Rollenaktivierung, Einladung an den Master und Statusmeldung.
    .DESCRIPTION
        Liest master-context.json und bricht ab, wenn die runId nicht zum Parameter passt. Meldet am Member an,
        prüft den Kontext (der Tenant darf nicht der Master sein), prüft die Rolle 'Tenant Governance
        Administrator' und aktiviert sie bei Bedarf über PIM (Abbruch, wenn weder aktiv noch aktivierbar), und
        schreibt erst danach member-status.json. Im Modus onboarding wird eine vorhandene gültige Einladung an
        den Master wiederverwendet, sonst eine neue gesendet. Die Sitzung wird beendet, sobald die Arbeit erledigt
        ist. Das Fenster bleibt bis zur Eingabetaste offen, bei Fehlern, damit die Meldung lesbar bleibt, und in
        Phase 1, weil die Annahme (Phase 2) fehlt.
    .OUTPUTS
        Boolean. $true bei Erfolg.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RunDirectory,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    $statusPath = Join-Path -Path $RunDirectory -ChildPath 'member-status.json'
    $state = New-MemberStatus -RunId $RunId
    $succeeded = $false
    $directoryValid = $false
    $transcriptPath = Join-Path -Path $RunDirectory -ChildPath 'member-transcript.txt'
    $transcriptStarted = $false
    $script:DiagnosticPhase = 'Member'

    try {
        if (-not (Test-RunDirectoryPath -RunDirectory $RunDirectory -RunId $RunId)) {
            throw "Der Pfad ist kein gültiger Laufordner für diesen Lauf: $RunDirectory"
        }

        $directoryValid = $true

        if ($script:DiagnosticEnabled) {
            try {
                Start-Transcript -LiteralPath $transcriptPath -Force -ErrorAction Stop | Out-Null
                $transcriptStarted = $true
                Write-Log -Message "Member-Transkript wird geschrieben: $transcriptPath"
            }
            catch {
                Write-Log -Level WARN -Message (
                    "Das Member-Transkript konnte nicht gestartet werden: $(
                        Protect-SensitiveText -Value $_.Exception.Message
                    )"
                )
            }
        }

        Write-DiagnosticLog -Message (
            "MemberProcessStart Phase=Member Pid=$PID RunDirectory=$RunDirectory RunId=$RunId " +
            "Diagnostic=$script:DiagnosticEnabled LogPath=$script:LogFilePath TranscriptPath=$transcriptPath"
        )
        Write-DiagnosticLog -Message "MemberStateInitial Status=$($state['status'])"

        $context = Read-JsonFile -Path (Join-Path -Path $RunDirectory -ChildPath 'master-context.json')

        if ($null -eq $context) {
            throw 'master-context.json fehlt oder ist ungültig.'
        }

        $contextRunId = [string] (Get-SafeProperty -InputObject $context -Name 'runId')

        if ($contextRunId -ne $RunId) {
            Write-DiagnosticLog -Level ERROR -Message (
                "MemberRunIdCheck Match=false ContextRunId=$contextRunId ExpectedRunId=$RunId"
            )
            throw (
                "Die runId in master-context.json ($contextRunId) stimmt nicht mit -RunId ($RunId) überein; " +
                'der Laufordner gehört nicht zu diesem Lauf.'
            )
        }
        Write-DiagnosticLog -Message "MemberRunIdCheck Match=true RunId=$RunId"

        $masterTenantId = [string] (Get-SafeProperty -InputObject $context -Name 'masterTenantId')
        $masterTenantFqdn = [string] (Get-SafeProperty -InputObject $context -Name 'masterTenantFqdn')
        $memberFqdn = [string] (Get-SafeProperty -InputObject $context -Name 'governedTenantFqdn')
        $memberTenantId = [string] (Get-SafeProperty -InputObject $context -Name 'governedTenantId')
        $mode = [string] (Get-SafeProperty -InputObject $context -Name 'mode')
        $rawDuration = Get-SafeProperty -InputObject $context -Name 'roleActivationDurationMinutes'
        $activationDuration = if ($null -ne $rawDuration -and "$rawDuration" -match '^\d+$') {
            [int] $rawDuration
        }
        else {
            $script:DefaultActivationDurationMinutes
        }
        $rawJustification = [string] (Get-SafeProperty -InputObject $context -Name 'roleActivationJustification')
        $activationJustification = if ([string]::IsNullOrWhiteSpace($rawJustification)) {
            $script:DefaultActivationJustification
        }
        else {
            $rawJustification
        }
        $activationTicketNumber = [string] (Get-SafeProperty -InputObject $context -Name 'roleActivationTicketNumber')
        $activationTicketSystem = [string] (Get-SafeProperty -InputObject $context -Name 'roleActivationTicketSystem')
        $script:UseDeviceCode = [bool] (Get-SafeProperty -InputObject $context -Name 'useDeviceCode' -Default $false)
        Write-DiagnosticLog -Message "MemberSignInMode UseDeviceCode=$script:UseDeviceCode"

        foreach ($tenantId in @($masterTenantId, $memberTenantId)) {
            if ($tenantId -notmatch $script:GuidPattern) {
                throw 'master-context.json enthält keine gültige Tenant-ID.'
            }
        }

        if ($memberTenantId -eq $masterTenantId) {
            throw (
                "Master und Member wurden auf denselben Tenant $masterTenantId aufgelöst. " +
                'Der Handshake zwischen einem Tenant und sich selbst ist nicht zulässig.'
            )
        }

        if (-not (Test-TenantIdentifier -Value $memberFqdn)) {
            throw 'master-context.json enthält keinen gültigen Member-Tenant.'
        }

        if (@('onboarding', 'reconciliation') -notcontains $mode) {
            throw "master-context.json enthält einen unbekannten Modus: '$mode'."
        }

        try {
            $Host.UI.RawUI.WindowTitle = "Governance-Handshake: Member $memberFqdn"
        }
        catch {
            Write-Verbose "Der Fenstertitel konnte nicht gesetzt werden: $($_.Exception.Message)"
        }

        Write-Log -Message "Member-Terminal für $memberFqdn (Modus $mode, Master $masterTenantFqdn)."
        Write-Log -Message "Melde am Member-Tenant $memberFqdn an. Angefordert: $($script:MemberRequiredScopes -join ', ')"

        $connectParameters = @{
            TenantId          = $memberFqdn
            ExpectedTenantId  = $memberTenantId
            Scopes            = $script:MemberRequiredScopes
            RequiredScopes    = $script:MemberRequiredScopes
            ForbiddenTenantId = $masterTenantId
        }
        $session = Connect-GovernanceTenant @connectParameters

        $state['memberTenantId'] = $session.TenantId

        $roleParameters = @{
            TenantFqdn               = $memberFqdn
            ExpectedTenantId         = $session.TenantId
            ForbiddenTenantId        = $masterTenantId
            ConnectScopes            = $script:MemberRequiredScopes
            RequiredScopes           = $script:MemberRequiredScopes
            Account                  = $session.Account
            RoleName                 = @($script:PrimaryGovernanceRoleName)
            DurationMinutes          = $activationDuration
            Justification            = $activationJustification
            TicketNumber             = $activationTicketNumber
            TicketSystem             = $activationTicketSystem
            ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutMinutes * 60)
        }
        $roleState = Assert-GovernanceRoleActive @roleParameters
        $state['roleActivated'] = [bool] $roleState.Activated
        $state['status'] = 'started'
        Save-MemberStatus -State $state -Path $statusPath

        if ($mode -eq 'onboarding') {
            $listParameters = @{
                GoverningTenantId = $masterTenantId
                GovernedTenantId  = $session.TenantId
                ValidOnly         = $true
            }
            $existing = @(Get-GovernanceInvitation @listParameters)

            if ($existing.Count -gt 0) {
                $invitation = $existing[0]
                $state['invitationReused'] = $true
                Write-Log -Message "Eine gültige Einladung an den Master besteht bereits und wird wiederverwendet: $($invitation.Id)"
            }
            else {
                Write-Log -Message "Sende die Governance-Einladung an den Master $masterTenantFqdn."
                $invitation = New-GovernanceInvitation -GoverningTenantId $masterTenantId
                $state['invitationReused'] = $false
            }

            if ($invitation.GovernedTenantName) {
                $state['memberTenantName'] = $invitation.GovernedTenantName
            }

            $state['invitationId'] = $invitation.Id

            if ($invitation.ExpirationUtc) {
                $state['expirationDateTime'] = $invitation.ExpirationUtc.ToString('o')
            }

            $state['status'] = 'invited'
            Save-MemberStatus -State $state -Path $statusPath
            Write-Log -Message "Einladung $($invitation.Id) an den Master gemeldet (wiederverwendet: $($state['invitationReused']))."
        }
        else {
            Write-Log -Message 'Modus reconciliation: Es ist keine Einladung nötig; die Anmeldung wurde gemeldet.'
        }

        $succeeded = $true
        Write-Log -Message 'Phase 2 (Annahme des Governance Requests) ist nicht umgesetzt. Dieses Fenster kann geschlossen werden.'
    }
    catch {
        $caught = $_
        $message = Get-GraphFailureMessage -ErrorRecord $caught -ForbiddenMessage $script:MemberForbiddenMessage
        $terminalStatus = Get-HandshakeStatusFromErrorRecord -ErrorRecord $caught
        $state['status'] = if ($terminalStatus -eq $script:FreshTokenRequiredStatus) {
            $script:FreshTokenRequiredStatus
        }
        else {
            'failed'
        }
        $state['error'] = $message

        # In einen nicht geprüften Pfad wird nie geschrieben.
        if ($directoryValid) {
            try {
                Save-MemberStatus -State $state -Path $statusPath
            }
            catch {
                Write-Verbose "Der Fehlerstatus konnte nicht geschrieben werden: $($_.Exception.Message)"
            }
        }

        if ($state['status'] -eq $script:FreshTokenRequiredStatus) {
            Write-Log -Level WARN -Message "Fresh token required: $message"
        }
        else {
            Write-Log -Level ERROR -Message "Fehler: $message"
        }
    }
    finally {
        Disconnect-GovernanceSession
    }

    try {
        Wait-ForEnter
    }
    finally {
        if ($transcriptStarted) {
            try {
                Stop-Transcript -ErrorAction Stop | Out-Null
            }
            catch {
                Write-Log -Level WARN -Message (
                    "Das Member-Transkript konnte nicht beendet werden: $(
                        Protect-SensitiveText -Value $_.Exception.Message
                    )"
                )
            }
        }
    }

    return $succeeded
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

# Beim Dot-Sourcing (etwa für Tests) werden nur die Funktionen bereitgestellt.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-LogFile -RequestedPath $LogPath

if ($Phase -eq 'Member') {
    if ($PSCmdlet.ParameterSetName -ne 'Member') {
        throw '-Phase Member verlangt -RunDirectory und -RunId.'
    }

    $memberSucceeded = Invoke-MemberPhase -RunDirectory $RunDirectory -RunId $RunId

    if ($memberSucceeded) {
        exit 0
    }

    exit 1
}

if ($PSCmdlet.ParameterSetName -ne 'Master') {
    throw '-RunDirectory und -RunId gehören zur Phase Member (-Phase Member).'
}

$memberListParameters = @{
    GovernedTenantFqdn  = $GovernedTenantFqdn
    ConfigurationPath   = $ConfigurationPath
    GoverningTenantFqdn = $GoverningTenantFqdn
}
$members = @(Get-GovernedTenantList @memberListParameters)

$masterParameters = @{
    GoverningTenantFqdn           = $GoverningTenantFqdn
    GovernedTenantFqdn            = $members
    RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    RoleActivationJustification   = $RoleActivationJustification
    RoleActivationTicketNumber    = $RoleActivationTicketNumber
    RoleActivationTicketSystem    = $RoleActivationTicketSystem
    TimeoutMinutes                = $TimeoutMinutes
    ScriptPath                    = $PSCommandPath
}
$handshakeResults = @(Invoke-MasterPhase @masterParameters)
$handshakeResults

if (@($handshakeResults | Where-Object { $_.Status -in @('Failed', 'FreshTokenRequired') }).Count -gt 0) {
    exit 1
}
