#Requires -Version 7.6

<#
.SYNOPSIS
    Governance-Handshake in einem Prozess: Der Member (Governed Tenant) sendet eine Governance-Einladung an den Master
    (Governing Tenant), der Master legt je Policy Template einen Governance Request an, und der Member nimmt ihn an.

.DESCRIPTION
    Die Verwendung der AzureApiEngine steht unter dem Vorbehalt der schriftlichen Freigabe durch Lennart.

    Der Handshake zwischen Master (Governing Tenant) und Member (Governed Tenant) besteht aus drei Schritten:
      1. Der Member sendet eine Governance-Einladung an den Master.
      2. Der Master antwortet mit einem Governance Request, der ein Policy Template trägt.
      3. Der Member nimmt den Request an; danach besteht die Governance-Beziehung.

    Phase 1 (Schritt 1) sendet die Einladung und bestätigt sie im Master. Phase 2 (Schritte 2 und 3) läuft mit
    -ConfigurationPath in derselben offenen Member-Sitzung, ohne zweite Anmeldung des Members: Sie ermittelt die
    verwalteten Templates der Tenant-Gruppe des Members (Schritt 7), gleicht sie mit den aktiven Beziehungen und den
    offenen Requests des Members ab (Missing, Stale, Current, PendingRequest), legt für fehlende und veraltete Templates
    je einen Request im Master an, nimmt ihn im Member an und prüft im Master, dass die Beziehung aktiv ist (Schritt 9).
    Verwaiste (Orphan) und leere (Empty) Beziehungen werden nur gemeldet; das Skript terminiert nichts. Ohne
    -ConfigurationPath entfällt Phase 2, und es läuft nur Phase 1.

    Das Skript ist der einzige Produktiveinstieg: ein Skript, ein Terminal, eine Engine. Anmeldung und alle
    Microsoft-Graph-Aufrufe (v1.0; einzige Ausnahme ist der einmalige Rückfall auf beta, wenn das Anlegen eines
    Requests mit v1.0 fehlschlägt) laufen über die AzureApiEngine, die einmal gestartet und im finally-Block
    gestoppt und freigegeben wird. Alle Tokens bleiben im Arbeitsspeicher. Es gibt weder ein zweites Fenster noch
    Statusdateien oder Laufordner; Tokens werden nie auf die Festplatte, in die Logdatei oder in Fehlermeldungen
    geschrieben.

    Ablauf:
      1. Parameter prüfen, Member-Liste bilden (höchstens 20 Member je Lauf), Engine-Modul prüfen und laden. Die
         Zeile #Requires -Version 7.6 stoppt jede ältere PowerShell-Version, auch Windows PowerShell 5.1.
      2. Die Tenant-IDs aller Tenants zuerst auflösen (Resolve-AzureTenantId). Mit -ConfigurationPath wird die
         Konfiguration davor gelesen: Gehört sie nicht zum Master, endet der Lauf vor jeder Auflösung und Anmeldung.
         Danach steht die Tenant-Gruppe jedes Members fest (siehe Schritt 7).
      3. Am Master anmelden (Browser). Das Konto wählt der Operator; es gibt keine Konto-Vorgaben. Vor dem ersten
         Graph-Aufruf wird geprüft: Tenant-ID, delegiertes Token, alle erforderlichen Scopes.
      4. Rolle im Master verwenden oder per PIM aktivieren (feste Reihenfolge, siehe unten). Nach einer Aktivierung
         meldet das Skript ein zweites Mal an, damit das Token die Rolle im Claim wids enthält.
      5. Je Member Tenant-ID und Modus bestimmen (nur lesend):
         onboarding     Zwischen Master und Member besteht keine aktive Beziehung. Der Member sendet eine
                        Einladung.
         reconciliation Es besteht mindestens eine aktive Beziehung (status active). Es wird keine Einladung
                        gesendet; Anmeldung und Rolle werden bestätigt, danach folgt Phase 2 (Schritt 9). Ohne
                        -ConfigurationPath bleibt es bei Status Ready nach der Anmeldung.
         Der Verwaltungsfilter für Phase 2 (Test-ManagedRelationship: nicht addOnTenant, nicht Template default,
         status active) beeinflusst den Modus nicht.
      6. Nur wenn mindestens ein Member im Modus onboarding ist: Einstellung canReceiveInvitations des Masters
         lesen. Ist sie aus, bricht das Skript vor der ersten Member-Anmeldung ab. Ein Fehler beim Master
         (Tenant-ID, Anmeldung, Rolle, Einladungseinstellung) beendet den Lauf mit einer Ausnahme, bevor ein Member
         bearbeitet wird. Eine nicht auflösbare Tenant-ID eines Members macht nur diesen Member zu Failed.
      7. Template-Ermittlung (Phase 2, nur lesend, nur mit -ConfigurationPath; sonst entfällt sie, und das Log nennt
         den Grund). Die Gruppe eines Members kommt aus der Konfiguration: tenantGroupBank (Template-Präfix Bnk),
         tenantGroupInhouse (Atr) und tenantGroupResource (Rss). Ein Member gehört genau einer Gruppe an; steht er in
         mehreren oder in keiner, ist er Failed, denn die Gruppe wird nie geraten. Danach liest der Master die
         Policy Templates aus Graph (GET governancePolicyTemplates, alle Seiten, nie aus dem Ordner
         governanceTemplates). Verwaltet sind Templates mit dem Namen <Präfix>-Tier<n>-<nn> (ohne Beachtung der
         Groß-/Kleinschreibung), nie das Template default. Je Member erscheinen eine Tabelle (Member, Group, Prefix,
         Template, Version, Tier, Assignments, Applications) und die Zählung (verwaltet, andere Gruppen ignoriert, nicht
         verwaltete Namen mit dem Präfix, default übersprungen). Hat die Gruppe keine verwalteten Templates, ist der
         Member Failed (zuerst New-GovernancePolicyTemplate.ps1 ausführen). Ein Member mit Fehler meldet sich nie
         an. Der Schritt liest nur, auch unter -WhatIf, und gilt für beide Modi.
      8. Je Member nacheinander: Restlaufzeit des Master-Tokens prüfen (mindestens 15 Minuten), am Member anmelden,
         Rolle bereitstellen, Restlaufzeit des Member-Tokens prüfen, Einladung (eine gültige vorhandene
         wiederverwenden, sonst senden) und Bestätigung im Master über Graph (Backoff für die Propagation). Die
         Member-Sitzung bleibt bis zum Ende oder Fehlschlag dieses Members offen. Ein Fehler bei einem Member,
         auch ein geöffneter Schutzschalter der Engine, macht nur diesen Member zu Failed; der Stapel läuft weiter.
      9. Abgleich, Request und Annahme (Phase 2, nur mit -ConfigurationPath) je Member in derselben Sitzung und in
         beiden Modi (bei onboarding nach der bestätigten Einladung):
         a. Der Master liest die aktiven Beziehungen des Members (status active; das Template default zählt nie)
            und seine offenen Requests (status pending).
         b. Je verwaltetem Template (policyId gleich Template-ID, Versionen als Zahlen verglichen): Missing (keine
            aktive Beziehung), Stale (die Version des Snapshots weicht ab), Current (gleiche Version) oder
            PendingRequest (für das Template liegt schon ein offener Request vor; es wird kein weiterer angelegt und
            der offene nicht angenommen). Nur gemeldet, nie bearbeitet: Orphan (Beziehung ohne Template im Master)
            und Empty (Beziehung, deren Template jetzt weder Rollenzuweisungen noch Anwendungen hat) als WARNING auf
            der Konsole und in der Logdatei sowie OtherGroup (Template einer anderen Gruppe) ohne Warnung.
         c. Unter -WhatIf endet der Ablauf hier und nennt, was gesendet würde.
         d. Der Master legt je Missing oder Stale Template einen Request an (POST governanceRequests, v1.0, mit
            governedTenantId und tenantGovernancePolicyTemplate@odata.bind; scheitert v1.0, folgt einmal beta mit
            governancePolicyTemplate@odata.bind, und der Rückfall wird protokolliert). Lehnt Microsoft Graph ab, weil
            für das Template schon eine aktive Beziehung besteht, zählt es als Current und nicht als Fehler.
         e. Der Member listet seine offenen Requests, ordnet jeden angelegten Request über die Request-ID aus der
            Antwort und über die policyId zu, zeigt den Snapshot (Template, Rollen, Anwendungen) und nimmt ihn an
            (PATCH status accepted). Jede Annahme fragt nach (ConfirmImpact High); mit -Confirm:$false entfällt
            die Rückfrage.
         f. Der Master liest die Beziehungen (Backoff 2, 4, 8, 16, danach 30 Sekunden, Zeitlimit -TimeoutMinutes), bis
            zu jedem angenommenen Request eine aktive Beziehung mit der erwarteten policyId und Version besteht.
         Ready ist der Member nur, wenn alles gelang; sonst Failed mit den Problemen in der Meldung.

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
    passen; sonst endet der Lauf vor jeder Anmeldung. Die Gruppen tenantGroupBank, tenantGroupInhouse und
    tenantGroupResource bestimmen das Template-Präfix des Members (Bnk, Atr, Rss) für die Template-Ermittlung. Ein
    Member wird über tenantPrimaryDomain (ohne Beachtung der Groß-/Kleinschreibung) oder, falls der Eintrag eine
    tenantId trägt, über die Tenant-ID gefunden. Nur mit diesem Parameter läuft Phase 2 (Template-Ermittlung, Request und
    Annahme); ohne ihn entfällt sie, und es läuft nur Phase 1.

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
    Optional (Standard 10). Wartezeit je Wartevorgang in Minuten: auf die Sichtbarkeit der Einladung im Master, in Phase 2
    auf die Sichtbarkeit der angelegten Requests im Member und auf die aktive Beziehung im Master (Backoff 2, 4, 8, 16,
    danach 30 Sekunden).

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
    Einladung wird im Master bestätigt. Die Template-Ermittlung liest die Templates der Tenant-Gruppen im Master und
    gibt je Member eine Tabelle aus; der Abgleich nennt, welche Requests angelegt würden (Status Planned), und ein
    Member ohne anstehende Requests ist Ready. Es werden keine Requests angelegt oder angenommen. Ist die Master-Rolle
    nur berechtigt, sind Modus, Einladungseinstellung und Templates nicht lesbar: Alle Member sind Planned (ein Member
    ohne eindeutige Tenant-Gruppe Failed), und kein Member wird angemeldet.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
        ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -Confirm:$false

    Alle Member der Konfiguration: Einladung (falls nötig), Abgleich, Requests, Annahme und Prüfung der Beziehungen. Mit
    -Confirm:$false entfällt die Rückfrage vor jeder Annahme; ohne die Angabe fragt das Skript bei jedem Request nach.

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
    RoleUsed, RoleActivated, Duration, DurationSeconds und Message sowie Templates (die ermittelten verwalteten
    Templates mit Id, DisplayName, Version, Tier, Part, RoleCount und ApplicationCount; leer ohne
    -ConfigurationPath) und TemplateCount (deren Anzahl) sowie den Zählwerten von Phase 2: Created (neu angelegte
    Beziehungen), Renewed (erneuerte), Current (aktuelle, auch bei abgelehntem Request wegen einer bestehenden aktiven
    Beziehung), Pending (offene Requests), Orphans und Empty (gemeldete verwaiste und leere Beziehungen). Created und
    Renewed zählen erst, wenn die Beziehung im Master mit der erwarteten Version aktiv ist; alle sechs sind 0, wenn
    Phase 2 nicht lief. Status Ready heißt mit -ConfigurationPath: alle Beziehungen sind hergestellt und geprüft.
    Die Standardansicht zeigt Member, Status, InvitationId und Duration; alle Eigenschaften stehen im Objekt. Der
    Exitcode ist 1, wenn mindestens ein Member Failed ist. Fehler vor dem ersten Member (Master) beenden das Skript mit
    einer Ausnahme.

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
              (TenantGovernance-Request.ReadWrite.All dient in Phase 2 dem Anlegen der Requests im Master, dem Lesen
              der Requests im Master und im Member und der Annahme im Member. Die Template-Ermittlung braucht im
              Master nur TenantGovernance-PolicyTemplate.Read.All; es kommt kein Scope hinzu.)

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
      Alle Aufrufe nutzen Microsoft Graph v1.0 (einschließlich der PIM-Endpunkte
      roleAssignmentScheduleInstances/filterByCurrentUser, roleEligibilityScheduleInstances/filterByCurrentUser
      und roleAssignmentScheduleRequests, governancePolicyTemplates für die Template-Ermittlung sowie
      governanceRequests für Anlegen, Lesen und Annahme). Einzige Ausnahme: Scheitert das Anlegen eines Requests mit
      v1.0, folgt genau ein Versuch mit beta (POST .../beta/directory/tenantGovernance/governanceRequests mit
      governancePolicyTemplate@odata.bind und der beta-URL des Templates; Entscheidung Lennart). Der Rückfall wird als
      WARN protokolliert; es gibt keine weiteren Beta-Aufrufe.

    Grenzen:
      - Phase 2 legt Requests an, nimmt sie an und prüft die Beziehungen. Terminierung gehört nicht dazu: Verwaiste
        (Orphan) und leere (Empty) Beziehungen werden nur als WARNING gemeldet, nie terminiert, und eine veraltete
        Beziehung wird nur über einen neuen Request erneuert.
      - Angenommen werden nur Requests, die dieser Lauf angelegt hat. Besteht für ein Template schon ein offener Request
        (PendingRequest), legt das Skript keinen weiteren an und nimmt den offenen nicht an; der Member ist dann Failed,
        bis der Request im Member bearbeitet wurde oder abgelaufen ist.
      - Das Anlegen der Requests bricht beim ersten Fehler ab (weitere Aufrufe würden mit hoher Wahrscheinlichkeit
        ebenfalls scheitern und den Schutzschalter der Engine öffnen); bereits angelegte Requests werden noch
        angenommen und geprüft. Ein leeres Template ohne Beziehung (weder Rollenzuweisungen noch Anwendungen) wird nicht
        angefordert.
      - Vor dem ersten Schreibzugriff von Phase 2 müssen beide Tokens noch mindestens 5 Minuten gelten.
      - Die Template-Ermittlung verwaltet nur Namen der Form <Präfix>-Tier<n>-<nn>. Altnamen wie Bnk-Tier0-Global
        gelten als nicht verwaltet (Warnung 'Nicht verwaltet'), auch wenn New-GovernancePolicyTemplate.ps1 sie
        mitverwaltet. Assignments in der Tabelle zählt die Einträge von delegatedAdministrationRoleAssignments
        (Rollenzuweisungen), Applications die von multiTenantApplicationsToProvision.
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
      - Die Logdatei enthält Tenant-FQDNs, Tenant-IDs, Einladungs- und Request-IDs, Template-Namen, angemeldete
        Konten und ggf. PIM-Ticketangaben, aber niemals Tokenwerte oder Bearer-Header.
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

# Microsoft Graph v1.0 (auch für die PIM-Prüfung und -Aktivierung). Einzige Ausnahme: der einmalige Rückfall auf beta,
# wenn das Anlegen eines Governance Requests mit v1.0 fehlschlägt (New-GovernanceRequest; Entscheidung Lennart).
$script:GraphV1 = 'https://graph.microsoft.com/v1.0'
$script:GraphBeta = 'https://graph.microsoft.com/beta'
$script:InvitationsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceInvitations"
$script:RelationshipsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceRelationships"
$script:SettingsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/settings"
$script:MeEndpoint = "$($script:GraphV1)/me"
$script:RoleAssignmentInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleEligibilityInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleAssignmentRequestsEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleRequests"
$script:PolicyTemplatesEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governancePolicyTemplates"
$script:RequestsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceRequests"
$script:BetaPolicyTemplatesEndpoint = "$($script:GraphBeta)/directory/tenantGovernance/governancePolicyTemplates"
$script:BetaRequestsEndpoint = "$($script:GraphBeta)/directory/tenantGovernance/governanceRequests"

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

# Tenant-Gruppen der Konfiguration (governanceRelationships.json) und ihr Namenspräfix der Templates
# (<Präfix>-Tier<n>-<nn>). Entscheidung Lennart (20. und 23.11.): Bnk, Atr und Rss. Ein Member gehört
# genau einer Gruppe an; Atruvia stellt das sicher. Das Systemtemplate 'default' wird nie verwaltet.
$script:TenantGroupPrefixes = [ordered]@{
    tenantGroupBank     = 'Bnk'
    tenantGroupInhouse  = 'Atr'
    tenantGroupResource = 'Rss'
}
$script:DefaultTemplateId = 'default'

$script:PrimaryGovernanceRoleName = 'Tenant Governance Administrator'
$script:FallbackGovernanceRoleName = 'Global Administrator'
# Feste Reihenfolge der Rollen. Die Rollen-IDs werden zur Laufzeit über den Anzeigenamen ermittelt (keine festen IDs).
$script:GovernanceRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
$script:DefaultActivationDurationMinutes = 60
$script:DefaultActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)'
# Tokens werden nicht erneuert: Je Tenant müssen mindestens so viele Minuten Token- und Rollenlaufzeit bleiben.
$script:MinimumRemainingMinutes = 15
# Phase 2 legt Requests an und nimmt sie an: Vor dem ersten Schreibzugriff müssen beide Sitzungen noch so lange gelten,
# damit kein Request ohne Annahme zurückbleibt.
$script:Phase2MinimumMinutes = 5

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
# IDs von Templates und Requests stehen im Pfad oder in einer URL: nur Buchstaben, Ziffern, Bindestrich und Unterstrich.
$script:SafeIdPattern = '^[0-9A-Za-z_-]{1,64}$'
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
# Template-Ermittlung (Phase 2, nur lesend)
# ---------------------------------------------------------------------------

function ConvertTo-TemplateVersionNumber {
    <#
    .SYNOPSIS
        Wandelt die Version eines Templates in eine ganze Zahl um; ist der Wert keine ganze Zahl, $null.
    .DESCRIPTION
        Graph liefert die Version als Text ('3'; die Dokumentation zeigt auch '1.0'). '3' und '3.0' ergeben 3.
        Leere Werte, Text und Versionen mit Nachkommaanteil (etwa '1.5') ergeben $null. Die Auswertung baut auf
        ConvertTo-GovernanceVersion auf, damit '1' und '1.0' im ganzen Skript gleich gelesen werden.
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

function Get-ManagedTemplate {
    <#
    .SYNOPSIS
        Liest die Policy Templates des Masters aus Microsoft Graph und liefert die verwalteten Templates eines Präfixes.
    .DESCRIPTION
        Nur lesend: GET /directory/tenantGovernance/governancePolicyTemplates (v1.0) über Invoke-Graph, alle Seiten
        (@odata.nextLink). Die Templates kommen immer aus Graph; der Ordner governanceTemplates wird nie gelesen. Der
        Aufruf gehört in die Master-Sitzung (Berechtigung TenantGovernance-PolicyTemplate.Read.All).

        Verwaltet ist ein Template, dessen Anzeigename ohne Beachtung der Groß-/Kleinschreibung zu
        <Präfix>-Tier<n>-<nn> passt (das Präfix wird mit [regex]::Escape maskiert, n und nn sind Ziffern 0 bis 9).
        Nicht verwaltet und nie geliefert sind:
          - das Systemtemplate mit der ID 'default' (gezählt als DefaultSkipped),
          - Namen, die mit dem Präfix beginnen, aber nicht zum Muster passen, etwa Altnamen wie 'Bnk-Tier0-Global'
            (Warnung 'Nicht verwaltet' mit dem Namen; gezählt als UnmanagedPrefix),
          - alle anderen Namen, also Templates anderer Tenant-Gruppen (nur gezählt als OtherGroup, ohne Warnung).
        Die Ergebnisse sind nach Tier und dann nach Teil (jeweils numerisch) sortiert.
    .PARAMETER Prefix
        Template-Präfix der Tenant-Gruppe (Bnk, Atr oder Rss).
    .PARAMETER Statistic
        Optional. Eine Hashtable, die die Funktion mit den Zählwerten füllt: Managed, OtherGroup, UnmanagedPrefix
        und DefaultSkipped.
    .PARAMETER AllTemplate
        Optional. Eine Liste, die die Funktion mit Id und DisplayName aller gelesenen Templates füllt, auch mit denen
        anderer Gruppen und mit default. Phase 2 braucht sie, um Beziehungen ohne Template (Orphan) von Beziehungen zu
        Templates anderer Gruppen (OtherGroup) zu unterscheiden.
    .OUTPUTS
        Je Template ein Objekt mit Id, DisplayName, Version (ganze Zahl; $null, wenn Graph keine liefert), Tier, Part,
        RoleCount (Einträge in delegatedAdministrationRoleAssignments) und ApplicationCount (Einträge in
        multiTenantApplicationsToProvision). Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Prefix,

        [hashtable] $Statistic,

        [System.Collections.Generic.List[object]] $AllTemplate
    )

    Assert-SessionKind -Kind Master -Operation 'Get-ManagedTemplate'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $nameRegex = [regex]::new(('^{0}-Tier([0-9]+)-([0-9]+)$' -f [regex]::Escape($Prefix)), $options)
    $managed = [System.Collections.Generic.List[object]]::new()
    $otherGroup = 0
    $unmanagedPrefix = 0
    $defaultSkipped = 0

    foreach ($item in @(Get-GraphCollection -Uri $script:PolicyTemplatesEndpoint)) {
        $id = [string] (Get-SafeProperty -InputObject $item -Name 'id')
        $name = [string] (Get-SafeProperty -InputObject $item -Name 'displayName')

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

        $managed.Add([pscustomobject]@{
                Id               = $id
                DisplayName      = $name
                Version          = $version
                Tier             = $tier
                Part             = $part
                RoleCount        = @(Get-SafeArray -InputObject $item -Name 'delegatedAdministrationRoleAssignments').Count
                ApplicationCount = @(Get-SafeArray -InputObject $item -Name 'multiTenantApplicationsToProvision').Count
            })
    }

    if ($PSBoundParameters.ContainsKey('Statistic')) {
        $Statistic['Managed'] = $managed.Count
        $Statistic['OtherGroup'] = $otherGroup
        $Statistic['UnmanagedPrefix'] = $unmanagedPrefix
        $Statistic['DefaultSkipped'] = $defaultSkipped
    }

    $managed | Sort-Object -Property Tier, Part, DisplayName, Id
}

# ---------------------------------------------------------------------------
# Phase 2: Abgleich, Requests und Annahme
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

function Get-VersionText {
    <#
    .SYNOPSIS
        Liefert eine Version als Text für Meldungen; ist keine Version lesbar, 'unbekannt'.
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
        Vergleicht zwei Versionen als ganze Zahlen; ist eine Seite keine Version ($null), sind sie nicht gleich.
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

function Get-RelationshipPolicy {
    <#
    .SYNOPSIS
        Liest policyId und Version aus dem policySnapshot einer Beziehung (Version als ganze Zahl, sonst $null).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'

    return [pscustomobject]@{
        PolicyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version  = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
    }
}

function ConvertTo-GovernanceRequestObject {
    <#
    .SYNOPSIS
        Überführt einen Graph-Governance-Request in ein Objekt mit normalisierten Feldern.
    .DESCRIPTION
        Template und Version des Requests stehen im policySnapshot (policyId und version; die Version wird als ganze
        Zahl gelesen, sonst $null). Der Ablauf wird als UTC-Zeit geliefert. RoleCount und ApplicationCount zählen die
        Einträge von delegatedAdministrationRoleAssignments und multiTenantApplicationsToProvision des Snapshots;
        Snapshot ist das Rohobjekt für die Anzeige vor der Annahme.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $snapshot = Get-SafeProperty -InputObject $Item -Name 'policySnapshot'

    return [pscustomobject]@{
        Id                = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        Status            = [string] (Get-SafeProperty -InputObject $Item -Name 'status')
        PolicyId          = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version           = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
        ExpirationUtc     = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
        RoleCount         = @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments').Count
        ApplicationCount  = @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision').Count
        Snapshot          = $snapshot
    }
}

function Get-GovernanceRequest {
    <#
    .SYNOPSIS
        Liest die Governance-Requests zwischen einem Master und einem Member; mit -PendingOnly nur die offenen.
    .DESCRIPTION
        GET /directory/tenantGovernance/governanceRequests (v1.0, alle Seiten). Die Liste enthält Requests, bei denen
        der angemeldete Tenant Governing oder Governed Tenant ist. Serverseitig wird nur nach governedTenantId gefiltert
        (einzelnes Prädikat wie bei Beziehungen und Einladungen); Master, Member, Status und Ablauf werden
        clientseitig geprüft. Mit -PendingOnly bleiben Requests mit status pending, die nicht abgelaufen sind; fehlt
        expirationDateTime, gilt der Request als nicht abgelaufen. Der Aufruf gehört in die Sitzung der Art -Kind: der
        Master liest, was er angelegt hat, der Member, was er annehmen kann. Aufruf immer mit @(...).
    .OUTPUTS
        Objekte von ConvertTo-GovernanceRequestObject.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $PendingOnly
    )

    Assert-SessionKind -Kind $Kind -Operation 'Get-GovernanceRequest'

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RequestsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $found = ConvertTo-GovernanceRequestObject -Item $item

        if ($found.GoverningTenantId -ne $GoverningTenantId -or $found.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($PendingOnly) {
            if ($found.Status -ne 'pending') {
                continue
            }

            if ($null -ne $found.ExpirationUtc -and $found.ExpirationUtc -le $now) {
                continue
            }
        }

        $found
    }
}

function Test-GovernanceRequestRefusal {
    <#
    .SYNOPSIS
        Erkennt die Ablehnung eines Requests, weil für das Template schon eine aktive Beziehung besteht.
    .DESCRIPTION
        Als Ablehnung gilt HTTP 409 (Conflict) oder eine Fehlermeldung, die auf eine bestehende oder doppelte Beziehung
        hinweist ('already exists', 'active relationship', 'duplicate' und deutsche Entsprechungen). Der genaue Fehler
        von Microsoft Graph ist live zu prüfen. Der Aufrufer behandelt die Ablehnung nicht als Fehler, bestätigt aber
        über eine frische Leseabfrage, dass die aktive Beziehung wirklich besteht.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ((Get-GraphStatusCode -ErrorRecord $ErrorRecord) -eq 409) {
        return $true
    }

    $text = Get-GraphErrorText -ErrorRecord $ErrorRecord
    $pattern = '(?i)already\s+(exist|has|have|an?\s+active|active)|(active|existing)\s+(governance\s+)?relationship|duplicate|bereits\s+(vorhanden|eine\s+aktive|aktiv)'

    return [bool] ($text -match $pattern)
}

function New-GovernanceRequest {
    <#
    .SYNOPSIS
        Legt im Master einen Governance Request für einen Member an, der ein Policy Template trägt.
    .DESCRIPTION
        POST /directory/tenantGovernance/governanceRequests (v1.0) mit governedTenantId und
        tenantGovernancePolicyTemplate@odata.bind (vollständige Template-URL); erwartet wird HTTP 201 mit dem Request
        (id, status pending, policySnapshot). Der Aufruf gehört in die Master-Sitzung.

        Schlägt der Aufruf mit v1.0 fehl, folgt genau ein Rückfall auf beta (Entscheidung Lennart): POST an den
        beta-Endpunkt mit governancePolicyTemplate@odata.bind und der beta-URL des Templates; der Rückfall wird als
        WARN protokolliert. Kein Rückfall gibt es bei HTTP 401, 403 und 429 (die API-Version ist nicht die Ursache)
        und bei Fehlern ohne HTTP-Antwort (unklar, ob der Request angelegt wurde). Bei einem Serverfehler (HTTP 5xx)
        prüft die Funktion vor dem Rückfall, ob der v1.0-Aufruf den Request doch angelegt hat, und sendet dann keinen
        zweiten.

        Lehnt Microsoft Graph den Request ab, weil für das Template schon eine aktive Beziehung besteht
        (Test-GovernanceRequestRefusal), ist das kein Fehler: Die Funktion liefert Refused = $true. Ob die Beziehung
        besteht, prüft der Aufrufer.
    .OUTPUTS
        PSCustomObject mit Refused, Request (ConvertTo-GovernanceRequestObject; bei Refused $null), Api (v1.0 oder
        beta) und Message (Text der Ablehnung).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [Parameter(Mandatory)]
        [string] $TemplateId
    )

    Assert-SessionKind -Kind Master -Operation 'New-GovernanceRequest'

    if ($GovernedTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GovernedTenantId"
    }

    if ($TemplateId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Template-ID: $TemplateId"
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $v1Body = [ordered]@{
        governedTenantId                            = $GovernedTenantId
        'tenantGovernancePolicyTemplate@odata.bind' = "$($script:PolicyTemplatesEndpoint)/$TemplateId"
    }
    $api = 'v1.0'
    $response = $null
    $v1Error = $null

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RequestsEndpoint -Body $v1Body
    }
    catch {
        $v1Error = $_
    }

    if ($null -ne $v1Error) {
        $v1Text = (Get-GraphErrorText -ErrorRecord $v1Error).Trim()

        if (Test-GovernanceRequestRefusal -ErrorRecord $v1Error) {
            return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $v1Text }
        }

        $statusCode = Get-GraphStatusCode -ErrorRecord $v1Error

        if ($statusCode -eq 0 -or $statusCode -in @(401, 403, 429)) {
            throw $v1Error
        }

        if ($statusCode -ge 500) {
            # Bei einem Serverfehler ist offen, ob der Request trotzdem angelegt wurde: erst nachsehen, dann beta versuchen.
            $listParameters = @{
                Kind              = 'Master'
                GoverningTenantId = [string] $script:ActiveSession.TenantId
                GovernedTenantId  = $GovernedTenantId
                PendingOnly       = $true
            }
            $existing = @(
                Get-GovernanceRequest @listParameters |
                    Where-Object { [string]::Equals($_.PolicyId, $TemplateId, $comparison) }
            )

            if ($existing.Count -gt 0) {
                Write-Log -Level WARN -Message (
                    "Der v1.0-Aufruf für das Template $TemplateId meldete einen Serverfehler ($v1Text), der Request " +
                    "$($existing[0].Id) besteht aber; es wird kein zweiter gesendet."
                )

                return [pscustomobject]@{ Refused = $false; Request = $existing[0]; Api = $api; Message = '' }
            }
        }

        Write-Log -Level WARN -Message (
            "Das Anlegen des Requests für das Template $TemplateId ist mit v1.0 fehlgeschlagen ($v1Text). " +
            'Einmaliger Rückfall auf beta (Schlüssel governancePolicyTemplate@odata.bind).'
        )

        $api = 'beta'
        $betaBody = [ordered]@{
            governedTenantId                      = $GovernedTenantId
            'governancePolicyTemplate@odata.bind' = "$($script:BetaPolicyTemplatesEndpoint)/$TemplateId"
        }
        $betaError = $null

        try {
            $response = Invoke-Graph -Method POST -Uri $script:BetaRequestsEndpoint -Body $betaBody
        }
        catch {
            $betaError = $_
        }

        if ($null -ne $betaError) {
            $betaText = (Get-GraphErrorText -ErrorRecord $betaError).Trim()

            if (Test-GovernanceRequestRefusal -ErrorRecord $betaError) {
                return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $betaText }
            }

            throw (
                "Der Request für das Template $TemplateId konnte weder mit v1.0 noch mit beta angelegt werden. " +
                "v1.0: $v1Text beta: $betaText"
            )
        }

        Write-Log -Message "Der Request für das Template $TemplateId wurde über beta angelegt."
    }

    $request = if ($null -ne $response) { ConvertTo-GovernanceRequestObject -Item $response } else { $null }

    if ($null -eq $request -or -not $request.Id) {
        throw (
            "Die Antwort auf den Request enthält keine ID (API $api). Ob der Request angelegt wurde, ist unklar; die " +
            'offenen Requests des Members im Master prüfen.'
        )
    }

    return [pscustomobject]@{ Refused = $false; Request = $request; Api = $api; Message = '' }
}

function Approve-GovernanceRequest {
    <#
    .SYNOPSIS
        Nimmt im Member einen offenen Governance Request an (PATCH status = accepted).
    .DESCRIPTION
        PATCH /directory/tenantGovernance/governanceRequests/{id} (v1.0) mit status = accepted; nur der Governed Tenant
        darf annehmen. Die Funktion unterstützt ShouldProcess mit ConfirmImpact High: Ein gewöhnlicher Lauf fragt je
        Request nach, mit -Confirm:$false entfällt die Rückfrage, und unter -WhatIf wird nichts gesendet. Die Antwort
        zeigt den neuen Status nicht verlässlich; ob die Beziehung entsteht, prüft Confirm-AcceptedRelationship im
        Master. Der Aufruf gehört in die Member-Sitzung.
    .PARAMETER RequestId
        ID des Requests (aus der Antwort auf das Anlegen).
    .PARAMETER Target
        Text für die Rückfrage: Member und Template des Requests.
    .OUTPUTS
        'Accepted' (PATCH gesendet) oder 'Declined' (Rückfrage verneint oder -WhatIf; nichts gesendet).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [string] $RequestId,

        [Parameter(Mandatory)]
        [string] $Target
    )

    Assert-SessionKind -Kind Member -Operation 'Approve-GovernanceRequest'

    if ($RequestId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Request-ID: $RequestId"
    }

    if (-not $PSCmdlet.ShouldProcess($Target, "Governance-Request $RequestId annehmen (PATCH status = accepted)")) {
        return 'Declined'
    }

    $uri = '{0}/{1}' -f $script:RequestsEndpoint, $RequestId
    $null = Invoke-Graph -Method PATCH -Uri $uri -Body ([ordered]@{ status = 'accepted' })

    return 'Accepted'
}

function Find-ActiveRelationship {
    <#
    .SYNOPSIS
        Sucht in einer Liste von Beziehungen die aktive Beziehung zu einem Template, bei Bedarf mit einer Version.
    .DESCRIPTION
        Rein rechnerisch, ohne Graph-Aufruf. Es zählen nur Beziehungen, die Test-ManagedRelationship bestehen (status
        active, nicht addOnTenant, nicht das Systemtemplate default), mit policySnapshot.policyId gleich -PolicyId.
        Ist -ExpectedVersion gesetzt, muss auch policySnapshot.version als Zahl gleich sein; $null verzichtet auf die
        Prüfung der Version.
    .OUTPUTS
        Die erste passende Beziehung oder $null.
    #>
    param(
        [object[]] $Relationship = @(),

        [Parameter(Mandatory)]
        [string] $PolicyId,

        [AllowNull()]
        [object] $ExpectedVersion = $null
    )

    foreach ($candidate in @($Relationship)) {
        if ($null -eq $candidate -or -not (Test-ManagedRelationship -Relationship $candidate)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $candidate

        if (-not [string]::Equals($policy.PolicyId, $PolicyId, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        if ($null -ne $ExpectedVersion -and -not (Test-VersionEqual -Left $policy.Version -Right $ExpectedVersion)) {
            continue
        }

        return $candidate
    }

    return $null
}

function Get-ReconciliationPlan {
    <#
    .SYNOPSIS
        Ordnet die verwalteten Templates eines Members den aktiven Beziehungen und offenen Requests zu (ohne Aufruf).
    .DESCRIPTION
        Rein rechnerisch: Die Funktion liest nichts und sendet nichts. Eine Beziehung zählt nur, wenn sie
        Test-ManagedRelationship besteht (status active, nicht addOnTenant, nicht das Systemtemplate default); sie
        gehört zu einem Template, wenn policySnapshot.policyId der Template-ID gleicht. Versionen werden als ganze
        Zahlen verglichen.

        Je verwaltetem Template gilt:
          Current         Eine aktive Beziehung mit der Version des Templates besteht.
          Stale           Es besteht eine aktive Beziehung, aber keine mit der Version des Templates (auch wenn eine
                          der beiden Versionen nicht lesbar ist). Ein neuer Request ist nötig.
          Missing         Es besteht keine aktive Beziehung. Ein Request ist nötig.
          PendingRequest  Für ein Template, das sonst Missing oder Stale wäre, liegt schon ein offener Request vor; es
                          wird kein weiterer angelegt.
        Nur gemeldet, nie bearbeitet:
          Orphan          Eine Beziehung, deren policyId zu keinem Template des Masters passt.
          Empty           Eine Beziehung, deren verwaltetes Template jetzt weder Rollenzuweisungen noch Anwendungen
                          hat. Sie wird nicht erneuert und weder als Current noch als Stale gezählt.
          OtherGroup      Eine Beziehung, deren Template existiert, aber nicht zu den verwalteten Templates dieser
                          Tenant-Gruppe gehört (andere Gruppe oder nicht verwalteter Name).
        EmptyTemplate sind leere Templates ohne Beziehung: Ein Request würde nur eine leere Beziehung anlegen, daher
        wird keiner angelegt. Work enthält je Template, für das ein Request anzulegen ist, Template, Kind (Missing
        oder Stale) und Relationship (bei Stale die vorhandene Beziehung), in der Reihenfolge der Templates.
    .PARAMETER Template
        Die verwalteten Templates der Tenant-Gruppe (Get-ManagedTemplate).
    .PARAMETER KnownTemplate
        Alle Templates des Masters mit Id (auch die anderer Gruppen und default); sie trennen Orphan von OtherGroup.
    .PARAMETER Relationship
        Die Beziehungen des Members aus Microsoft Graph (alle Status).
    .PARAMETER Request
        Die offenen Requests des Members (Get-GovernanceRequest -PendingOnly).
    #>
    param(
        [object[]] $Template = @(),

        [object[]] $KnownTemplate = @(),

        [object[]] $Relationship = @(),

        [object[]] $Request = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $managedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $knownIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $missing = [System.Collections.Generic.List[object]]::new()
    $stale = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.List[object]]::new()
    $orphan = [System.Collections.Generic.List[object]]::new()
    $empty = [System.Collections.Generic.List[object]]::new()
    $otherGroup = [System.Collections.Generic.List[object]]::new()
    $emptyTemplate = [System.Collections.Generic.List[object]]::new()
    $work = [System.Collections.Generic.List[object]]::new()
    $active = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in @($Template)) {
        if ($null -ne $entry) {
            [void] $managedIds.Add([string] $entry.Id)
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($KnownTemplate)) {
        if ($null -ne $entry) {
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($Relationship)) {
        if ($null -eq $entry -or -not (Test-ManagedRelationship -Relationship $entry)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $entry
        $active.Add([pscustomobject]@{ Relationship = $entry; PolicyId = $policy.PolicyId; Version = $policy.Version })
    }

    foreach ($wrapper in $active) {
        if ($managedIds.Contains($wrapper.PolicyId)) {
            continue
        }

        if ($knownIds.Contains($wrapper.PolicyId)) {
            $otherGroup.Add($wrapper.Relationship)
        }
        else {
            $orphan.Add($wrapper.Relationship)
        }
    }

    foreach ($managedTemplate in @($Template)) {
        if ($null -eq $managedTemplate) {
            continue
        }

        $templateId = [string] $managedTemplate.Id
        $matching = @($active | Where-Object { [string]::Equals($_.PolicyId, $templateId, $comparison) })
        $isEmpty = ([int] $managedTemplate.RoleCount -eq 0) -and ([int] $managedTemplate.ApplicationCount -eq 0)
        $kind = 'Missing'
        $existing = $null

        if ($matching.Count -gt 0) {
            if ($isEmpty) {
                $empty.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $matching[0].Relationship })
                continue
            }

            $upToDate = @($matching | Where-Object { Test-VersionEqual -Left $_.Version -Right $managedTemplate.Version })

            if ($upToDate.Count -gt 0) {
                $current.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $upToDate[0].Relationship })
                continue
            }

            $kind = 'Stale'
            $existing = $matching[0].Relationship
        }
        elseif ($isEmpty) {
            $emptyTemplate.Add($managedTemplate)
            continue
        }

        $openRequest = @(
            $Request | Where-Object {
                $null -ne $_ -and [string]::Equals([string] $_.PolicyId, $templateId, $comparison)
            }
        )

        if ($openRequest.Count -gt 0) {
            $pending.Add([pscustomobject]@{ Template = $managedTemplate; Request = $openRequest[0] })
            continue
        }

        if ($kind -eq 'Stale') {
            $stale.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $existing })
        }
        else {
            $missing.Add($managedTemplate)
        }

        $work.Add([pscustomobject]@{ Template = $managedTemplate; Kind = $kind; Relationship = $existing })
    }

    return [pscustomobject]@{
        Missing        = $missing.ToArray()
        Stale          = $stale.ToArray()
        Current        = $current.ToArray()
        PendingRequest = $pending.ToArray()
        Orphan         = $orphan.ToArray()
        Empty          = $empty.ToArray()
        OtherGroup     = $otherGroup.ToArray()
        EmptyTemplate  = $emptyTemplate.ToArray()
        Work           = $work.ToArray()
    }
}

function Write-ReconciliationReport {
    <#
    .SYNOPSIS
        Gibt den Abgleich eines Members aus; verwaiste und leere Beziehungen erscheinen als WARNING.
    .DESCRIPTION
        Eine Zeile mit den Zählwerten und je Template und Beziehung eine Zeile. Orphan und Empty sind Warnungen
        (Konsole und, falls gesetzt, -LogPath); sie werden nur gemeldet, es wird nichts terminiert. OtherGroup erscheint
        ohne Warnung, denn Beziehungen zu Templates anderer Gruppen sind kein Befund.
    .PARAMETER Reconciliation
        Das Ergebnis von Get-ReconciliationPlan.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Reconciliation
    )

    $summary = (
        "Missing $(@($Reconciliation.Missing).Count), Stale $(@($Reconciliation.Stale).Count), " +
        "Current $(@($Reconciliation.Current).Count), PendingRequest $(@($Reconciliation.PendingRequest).Count), " +
        "Orphan $(@($Reconciliation.Orphan).Count), Empty $(@($Reconciliation.Empty).Count), " +
        "OtherGroup $(@($Reconciliation.OtherGroup).Count)"
    )
    Write-Log -Message "Abgleich für ${Member}: $summary."

    foreach ($entry in @($Reconciliation.Missing)) {
        Write-Log -Message (
            "${Member}: Template '$($entry.DisplayName)' (Version $(Get-VersionText -Value $entry.Version)): keine aktive " +
            'Beziehung (Missing); ein Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Stale)) {
        $actual = (Get-RelationshipPolicy -Relationship $entry.Relationship).Version
        Write-Log -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung hat die Version " +
            "$(Get-VersionText -Value $actual), das Template die Version $(Get-VersionText -Value $entry.Template.Version) " +
            '(Stale); ein neuer Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Current)) {
        Write-Log -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung ist aktuell (Current, Version " +
            "$(Get-VersionText -Value $entry.Template.Version))."
        )
    }

    foreach ($entry in @($Reconciliation.PendingRequest)) {
        Write-Log -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Ein offener Request besteht bereits (PendingRequest, " +
            "ID $($entry.Request.Id)); es wird kein weiterer angelegt."
        )
    }

    foreach ($entry in @($Reconciliation.EmptyTemplate)) {
        Write-Log -Message (
            "${Member}: Template '$($entry.DisplayName)' hat weder Rollenzuweisungen noch Anwendungen und keine " +
            'Beziehung; es wird kein Request angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Orphan)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        Write-Log -Level WARN -Message (
            "${Member}: Verwaiste Beziehung $relationshipId (Orphan): Zu ihrer Template-ID '$($policy.PolicyId)' " +
            'gibt es im Master kein Template. Sie wird nur gemeldet; es wird nichts terminiert.'
        )
    }

    foreach ($entry in @($Reconciliation.Empty)) {
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry.Relationship -Name 'id')
        Write-Log -Level WARN -Message (
            "${Member}: Leere Beziehung $relationshipId (Empty): Das Template '$($entry.Template.DisplayName)' hat " +
            'weder Rollenzuweisungen noch Anwendungen. Sie wird nur gemeldet; es wird nichts terminiert und nichts ' +
            'erneuert.'
        )
    }

    foreach ($entry in @($Reconciliation.OtherGroup)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        Write-Log -Message (
            "${Member}: Die Beziehung $relationshipId gehört zum Template '$($policy.PolicyId)', das nicht zu den " +
            'verwalteten Templates dieser Tenant-Gruppe zählt (OtherGroup); sie wird ignoriert.'
        )
    }
}

function Write-RequestSnapshot {
    <#
    .SYNOPSIS
        Gibt vor der Annahme eine Zusammenfassung des Snapshots eines Requests aus: Template, Rollen, Anwendungen.
    .DESCRIPTION
        Der Snapshot ist der Inhalt, den der Member mit der Annahme übernimmt. Je Rollenzuweisung erscheinen Gruppe
        und Rollennamen, je Anwendung Anzeigename und appId. Der Templatename stammt aus dem Template, aus dem der
        Request angelegt wurde; der Snapshot trägt keinen Namen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Request,

        [Parameter(Mandatory)]
        [object] $Template
    )

    Write-Log -Message (
        "Snapshot des Requests $($Request.Id) für ${Member}: Template '$($Template.DisplayName)' (Version " +
        "$(Get-VersionText -Value $Request.Version)), Rollenzuweisungen: $($Request.RoleCount), " +
        "Anwendungen: $($Request.ApplicationCount)."
    )

    foreach ($roleAssignment in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        $group = Get-SafeProperty -InputObject $roleAssignment -Name 'group'
        $roleNames = @(
            foreach ($role in @(Get-SafeArray -InputObject $roleAssignment -Name 'roleTemplates')) {
                $roleName = [string] (Get-SafeProperty -InputObject $role -Name 'name')

                if ($roleName) { $roleName } else { [string] (Get-SafeProperty -InputObject $role -Name 'id') }
            }
        )
        Write-Log -Message (
            "  Rollenzuweisung: Gruppe $([string] (Get-SafeProperty -InputObject $group -Name 'id')): " +
            ($roleNames -join ', ')
        )
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        Write-Log -Message (
            "  Anwendung: $([string] (Get-SafeProperty -InputObject $application -Name 'displayName')) " +
            "($([string] (Get-SafeProperty -InputObject $application -Name 'appId')))"
        )
    }
}

function Wait-GovernanceCondition {
    <#
    .SYNOPSIS
        Wiederholt eine Prüfung mit Backoff, bis sie erfüllt ist oder -TimeoutSeconds abgelaufen sind.
    .DESCRIPTION
        Für die Propagation: Ein neuer Request erscheint im Member und eine neue Beziehung im Master erst nach einer
        Verzögerung. Der Skriptblock liefert $true, wenn die Bedingung erfüllt ist. Die Wartezeit wächst von 2 über 4,
        8 und 16 auf höchstens 30 Sekunden. Als verstrichene Zeit gilt der größere Wert aus Uhrzeit und Summe der
        Wartezeiten; bei -TimeoutSeconds 0 erfolgt genau eine Prüfung. Eine Ausnahme des Skriptblocks (etwa ein
        Graph-Fehler) beendet das Warten und geht an den Aufrufer.
    .PARAMETER Condition
        Skriptblock, der $true liefert, sobald die Bedingung erfüllt ist.
    .PARAMETER Description
        Text für die Meldung vor jeder Wartezeit.
    .OUTPUTS
        PSCustomObject mit Met, Attempts und WaitedSeconds.
    #>
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Condition,

        [Parameter(Mandatory)]
        [string] $Description,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $waited = 0
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $outputs = @(& $Condition)
        $met = ($outputs.Count -gt 0) -and [bool] $outputs[$outputs.Count - 1]

        if ($met) {
            return [pscustomobject]@{ Met = $true; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $remaining = $TimeoutSeconds - [Math]::Max($stopwatch.Elapsed.TotalSeconds, $waited)

        if ($remaining -le 0) {
            return [pscustomobject]@{ Met = $false; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $pause = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message "${Description}. Versuch $attempt, erneuter Versuch in $pause Sekunden."
        Start-Sleep -Seconds $pause
        $waited += $pause
        $delay = [Math]::Min(30, $delay * 2)
    }
}

function Invoke-RequestCreation {
    <#
    .SYNOPSIS
        Legt im Master die Requests für die Templates an, die fehlen oder veraltet sind (Missing, Stale).
    .DESCRIPTION
        Der Aufruf gehört in die Master-Sitzung. Die Requests entstehen nacheinander (New-GovernanceRequest: v1.0, bei
        einem Fehler einmal beta). Der erste Fehler beendet die Schleife, denn weitere Aufrufe würden mit hoher
        Wahrscheinlichkeit ebenfalls scheitern und könnten den Schutzschalter der Engine öffnen; die übrigen Templates
        bleiben unbearbeitet und erscheinen als Problem.

        Lehnt Microsoft Graph einen Request ab, weil schon eine aktive Beziehung zum Template besteht, liest die
        Funktion die Beziehungen frisch. Besteht eine aktive Beziehung zum Template, zählt es als Current (eine veraltete
        Beziehung wird dabei gewarnt, denn sie lässt sich auf diesem Weg nicht erneuern); sonst ist es ein Problem.
    .PARAMETER Work
        Die Einträge Work aus Get-ReconciliationPlan (Template und Kind).
    .OUTPUTS
        PSCustomObject mit Sent (die angelegten Requests: Template, Kind, RequestId, Request, Api), Current (Anzahl der
        Ablehnungen, die als Current gelten) und Problems (Meldungen).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Work,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-RequestCreation'

    $sent = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $currentCount = 0
    $position = 0

    foreach ($item in $Work) {
        $position++
        $name = [string] $item.Template.DisplayName
        $versionText = Get-VersionText -Value $item.Template.Version
        Write-Log -Message "${MemberFqdn}: Lege den Request für das Template '$name' (Version $versionText, $($item.Kind)) an."

        try {
            $attempt = New-GovernanceRequest -GovernedTenantId $MemberTenantId -TemplateId ([string] $item.Template.Id)
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add("Der Request für das Template '$name' konnte nicht angelegt werden: $failure")
            break
        }

        if (-not $attempt.Refused) {
            Write-Log -Message "${MemberFqdn}: Request $($attempt.Request.Id) für '$name' angelegt (API $($attempt.Api))."
            $sent.Add([pscustomobject]@{
                    Template  = $item.Template
                    Kind      = [string] $item.Kind
                    RequestId = [string] $attempt.Request.Id
                    Request   = $attempt.Request
                    Api       = [string] $attempt.Api
                })
            continue
        }

        # Abgelehnt, weil schon eine aktive Beziehung bestehen soll: frisch lesen und das bestätigen.
        try {
            $relationshipParameters = @{
                GovernedTenantId  = $MemberTenantId
                GoverningTenantId = $MasterTenantId
            }
            $relationships = @(Get-GovernanceRelationship @relationshipParameters)
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)); die Beziehungen konnten " +
                "zur Prüfung nicht gelesen werden: $failure"
            )
            break
        }

        if ($null -eq (Find-ActiveRelationship -Relationship $relationships -PolicyId ([string] $item.Template.Id))) {
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)), aber es besteht keine " +
                'aktive Beziehung zu diesem Template.'
            )
            break
        }

        $currentCount++

        if ($item.Kind -eq 'Stale') {
            Write-Log -Level WARN -Message (
                "${MemberFqdn}: Das Template '$name' ist veraltet, doch Microsoft Graph lehnt den Request ab, weil bereits " +
                'eine aktive Beziehung besteht. Sie zählt als Current; eine Erneuerung ist so nicht möglich (' +
                "Terminierung gehört nicht zu diesem Lauf). Meldung: $($attempt.Message)"
            )
        }
        else {
            Write-Log -Message (
                "${MemberFqdn}: Für das Template '$name' besteht bereits eine aktive Beziehung (Request abgelehnt); " +
                'sie zählt als Current.'
            )
        }
    }

    $notProcessed = @($Work).Count - $position

    if ($problems.Count -gt 0 -and $notProcessed -gt 0) {
        $problems.Add("Die übrigen $notProcessed Template(s) wurden nicht bearbeitet.")
    }

    return [pscustomobject]@{
        Sent     = $sent.ToArray()
        Current  = $currentCount
        Problems = $problems.ToArray()
    }
}

function Invoke-RequestAcceptance {
    <#
    .SYNOPSIS
        Nimmt im Member die angelegten Requests an: warten, bis sie sichtbar sind, zuordnen, anzeigen, annehmen.
    .DESCRIPTION
        Der Aufruf gehört in die Member-Sitzung. Die Funktion listet die offenen Requests des Members (Backoff 2, 4, 8,
        16, danach 30 Sekunden, bis alle angelegten sichtbar sind), ordnet jeden angelegten Request über die ID aus der
        Antwort auf das Anlegen und über die policyId dem Template zu, zeigt den Snapshot (Write-RequestSnapshot) und
        nimmt ihn mit Approve-GovernanceRequest an (ShouldProcess, ConfirmImpact High). Nie angenommen wird ein
        Request, der nicht sichtbar ist oder zu einem anderen Template gehört. Weicht die Version des Snapshots von der
        des Templates ab (das Template hat sich zwischenzeitlich geändert), wird gewarnt und der Snapshot gilt als
        erwartete Version. Ein Fehler beim Annehmen beendet die Schleife; die übrigen Requests bleiben offen. Eine
        verneinte Rückfrage lässt nur diesen Request offen.
    .PARAMETER Sent
        Die angelegten Requests (Sent aus Invoke-RequestCreation).
    .OUTPUTS
        PSCustomObject mit Accepted (Template, Kind, RequestId, ExpectedVersion), Pending (Anzahl der Requests, die
        offen bleiben) und Problems (Meldungen).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Sent,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Member -Operation 'Invoke-RequestAcceptance'

    $accepted = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $pendingCount = 0
    $visible = @{}

    try {
        $waitParameters = @{
            Description    = 'Die angelegten Requests sind im Member noch nicht sichtbar (Propagation)'
            TimeoutSeconds = $TimeoutSeconds
            Condition      = {
                $openNow = @(
                    Get-GovernanceRequest -Kind Member -GoverningTenantId $MasterTenantId -GovernedTenantId $MemberTenantId -PendingOnly
                )

                foreach ($entry in $Sent) {
                    foreach ($candidate in $openNow) {
                        if ($candidate.Id -eq $entry.RequestId) {
                            $visible[$entry.RequestId] = $candidate
                        }
                    }
                }

                return ($visible.Count -ge @($Sent).Count)
            }
        }
        $null = Wait-GovernanceCondition @waitParameters
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
        $problems.Add("Die offenen Requests konnten im Member nicht gelesen werden: $failure Es wurde nichts angenommen.")

        return [pscustomobject]@{
            Accepted = @()
            Pending  = @($Sent).Count
            Problems = $problems.ToArray()
        }
    }

    $position = 0

    foreach ($entry in $Sent) {
        $position++
        $name = [string] $entry.Template.DisplayName

        if (-not $visible.ContainsKey($entry.RequestId)) {
            $pendingCount++
            $problems.Add(
                "Der Request $($entry.RequestId) für '$name' ist im Member nach $TimeoutSeconds Sekunden nicht sichtbar " +
                '(Propagation-Timeout); er wurde nicht angenommen und bleibt offen.'
            )
            continue
        }

        $request = $visible[$entry.RequestId]

        if (-not [string]::Equals([string] $request.PolicyId, [string] $entry.Template.Id, $comparison)) {
            $pendingCount++
            $problems.Add(
                "Der Request $($entry.RequestId) gehört zum Template '$($request.PolicyId)' statt zu '$name' " +
                "($($entry.Template.Id)); er wurde nicht angenommen und bleibt offen."
            )
            continue
        }

        $expectedVersion = $entry.Template.Version

        if ($null -ne $request.Version) {
            if ($null -ne $expectedVersion -and $request.Version -ne $expectedVersion) {
                Write-Log -Level WARN -Message (
                    "${MemberFqdn}: Der Snapshot des Requests für '$name' hat die Version $($request.Version), das Template " +
                    "bei der Ermittlung die Version $expectedVersion (zwischenzeitlich geändert?). Maßgeblich ist der Snapshot."
                )
            }

            $expectedVersion = $request.Version
        }

        Write-RequestSnapshot -Member $MemberFqdn -Request $request -Template $entry.Template

        try {
            $outcome = Approve-GovernanceRequest -RequestId ([string] $request.Id) -Target "${MemberFqdn}: Template '$name'"
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
            $unaccepted = @($Sent).Count - $position + 1
            $pendingCount += $unaccepted
            $problems.Add(
                "Der Request für '$name' konnte nicht angenommen werden: $failure Die Annahme wurde abgebrochen; " +
                "$unaccepted Request(s) bleiben offen."
            )
            break
        }

        if ($outcome -eq 'Accepted') {
            Write-Log -Message "${MemberFqdn}: Request $($request.Id) für '$name' angenommen."
            $accepted.Add([pscustomobject]@{
                    Template        = $entry.Template
                    Kind            = [string] $entry.Kind
                    RequestId       = [string] $entry.RequestId
                    ExpectedVersion = $expectedVersion
                })
        }
        else {
            $pendingCount++
            $problems.Add(
                "Die Annahme des Requests für '$name' wurde nicht bestätigt (Rückfrage verneint); der Request bleibt offen."
            )
        }
    }

    return [pscustomobject]@{
        Accepted = $accepted.ToArray()
        Pending  = $pendingCount
        Problems = $problems.ToArray()
    }
}

function Confirm-AcceptedRelationship {
    <#
    .SYNOPSIS
        Prüft im Master, ob zu den angenommenen Requests aktive Beziehungen mit der erwarteten Version entstanden sind.
    .DESCRIPTION
        Der Aufruf gehört in die Master-Sitzung. Die Funktion liest die Beziehungen des Members mit Backoff (2, 4, 8, 16,
        danach 30 Sekunden) bis -TimeoutSeconds, bis zu jedem angenommenen Request eine Beziehung mit status active,
        der erwarteten policyId und der erwarteten Version besteht (Find-ActiveRelationship). Ein Graph-Fehler beim Lesen
        geht an den Aufrufer.
    .PARAMETER Accepted
        Die angenommenen Requests (Accepted aus Invoke-RequestAcceptance).
    .OUTPUTS
        PSCustomObject mit Verified und Unverified (je die Einträge aus -Accepted).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Accepted,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-AcceptedRelationship'

    $verified = @{}
    $waitParameters = @{
        Description    = 'Die Beziehungen sind im Master noch nicht aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)

            foreach ($entry in $Accepted) {
                if ($verified.ContainsKey($entry.RequestId)) {
                    continue
                }

                $findParameters = @{
                    Relationship    = $relationships
                    PolicyId        = [string] $entry.Template.Id
                    ExpectedVersion = $entry.ExpectedVersion
                }

                if ($null -ne (Find-ActiveRelationship @findParameters)) {
                    $verified[$entry.RequestId] = $true
                }
            }

            return ($verified.Count -ge @($Accepted).Count)
        }
    }
    $null = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Verified   = @($Accepted | Where-Object { $verified.ContainsKey($_.RequestId) })
        Unverified = @($Accepted | Where-Object { -not $verified.ContainsKey($_.RequestId) })
    }
}

function Format-Phase2Count {
    <#
    .SYNOPSIS
        Formatiert die Zählwerte von Phase 2 für Meldungen.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    return (
        "Created $($Count.Created), Renewed $($Count.Renewed), Current $($Count.Current), Pending $($Count.Pending), " +
        "Orphans $($Count.Orphans), Empty $($Count.Empty)"
    )
}

function New-Phase2Result {
    <#
    .SYNOPSIS
        Erzeugt das Ergebnis von Phase 2 für einen Member: Status, Meldung und Zählwerte.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Ready', 'Failed', 'Planned')]
        [string] $Status,

        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    return [pscustomobject]@{
        Status  = $Status
        Message = $Message
        Created = [int] $Count.Created
        Renewed = [int] $Count.Renewed
        Current = [int] $Count.Current
        Pending = [int] $Count.Pending
        Orphans = [int] $Count.Orphans
        Empty   = [int] $Count.Empty
    }
}

function Invoke-MemberPhase2 {
    <#
    .SYNOPSIS
        Phase 2 in der offenen Member-Sitzung: Abgleich, Requests anlegen, annehmen und die Beziehungen prüfen.
    .DESCRIPTION
        Der Aufruf gehört in Use-GovernanceSession mit der Member-Sitzung (Aufruf aus Invoke-MemberPhase1, in beiden
        Modi, bei onboarding nach der bestätigten Einladung). Grundlage sind die verwalteten Templates des Members aus
        der Template-Ermittlung ($Plan.Templates); ohne sie (kein -ConfigurationPath) entfällt Phase 2 und die
        Funktion liefert $null. Ablauf:
          1. Master (verschachtelte Master-Sitzung): die Beziehungen des Members und seine offenen Requests lesen.
          2. Abgleich (Get-ReconciliationPlan) und Ausgabe (Write-ReconciliationReport): Missing, Stale, Current,
             PendingRequest sowie Orphan, Empty und OtherGroup. Orphan und Empty sind nur eine WARNING; es wird nichts
             terminiert und nichts erneuert.
          3. Ein offener Request zu einem Template wird nicht doppelt angelegt und nicht angenommen (angenommen werden
             nur Requests, die dieser Lauf angelegt hat); der Member ist dann Failed, denn sein Stand ist nicht
             hergestellt.
          4. Unter -WhatIf endet die Funktion hier und gibt aus, was gesendet würde (Status Planned).
          5. Vor dem ersten Schreibzugriff müssen beide Sitzungen noch mindestens 5 Minuten gelten.
          6. Master: je Missing oder Stale ein Request (Invoke-RequestCreation: v1.0, einmaliger Rückfall auf beta).
          7. Member: die angelegten Requests auflisten, über Request-ID und policyId zuordnen, den Snapshot anzeigen und
             annehmen (Invoke-RequestAcceptance; mit Rückfrage je Request, außer mit -Confirm:$false).
          8. Master: die Beziehungen lesen, bis zu jedem angenommenen Request eine aktive Beziehung mit der erwarteten
             policyId und Version besteht (Confirm-AcceptedRelationship; Backoff, Zeitlimit -TimeoutSeconds).
        Created zählt neue Beziehungen (Missing), Renewed erneuerte (Stale), jeweils erst nach der Prüfung in Schritt 8.
        Current zählt die aktuellen Beziehungen und die Ablehnungen wegen einer bestehenden aktiven Beziehung. Pending
        zählt offene Requests, Orphans und Empty die gemeldeten Beziehungen. Ready nur, wenn alles gelang; sonst Failed
        mit der Meldung der Probleme. Die Funktion terminiert nichts.
    .PARAMETER Plan
        Der Plan des Members (Get-MemberPlan) mit den Templates und allen bekannten Templates des Masters.
    .OUTPUTS
        PSCustomObject mit Status (Ready, Failed, Planned), Message, Created, Renewed, Current, Pending, Orphans und
        Empty; $null, wenn Phase 2 für diesen Member entfällt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession

    $managed = @(Get-SafeArray -InputObject $Plan -Name 'Templates')

    if ($managed.Count -eq 0) {
        return $null
    }

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId
    $problems = [System.Collections.Generic.List[string]]::new()
    $totals = [ordered]@{ Created = 0; Renewed = 0; Current = 0; Pending = 0; Orphans = 0; Empty = 0 }

    Write-Log -Message "${memberFqdn}: Phase 2 (Abgleich, Request und Annahme) mit $($managed.Count) verwalteten Templates."

    try {
        $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            [pscustomobject]@{
                Relationship = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterId)
                Request      = @(Get-GovernanceRequest -Kind Master -GoverningTenantId $masterId -GovernedTenantId $memberId -PendingOnly)
            }
        }
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage

        throw "Die Beziehungen und offenen Requests des Members konnten im Master nicht gelesen werden: $failure"
    }

    $reconciliationParameters = @{
        Template      = $managed
        KnownTemplate = @(Get-SafeArray -InputObject $Plan -Name 'KnownTemplates')
        Relationship  = @($read.Relationship)
        Request       = @($read.Request)
    }
    $reconciliation = Get-ReconciliationPlan @reconciliationParameters
    Write-ReconciliationReport -Member $memberFqdn -Reconciliation $reconciliation

    $work = @($reconciliation.Work)
    $totals.Current = @($reconciliation.Current).Count
    $totals.Pending = @($reconciliation.PendingRequest).Count
    $totals.Orphans = @($reconciliation.Orphan).Count
    $totals.Empty = @($reconciliation.Empty).Count

    if ($totals.Pending -gt 0) {
        $pendingNames = @(
            $reconciliation.PendingRequest | ForEach-Object { "'$($_.Template.DisplayName)' (Request $($_.Request.Id))" }
        ) -join ', '
        $problems.Add(
            "Für $($totals.Pending) Template(s) liegt bereits ein offener Request vor: $pendingNames. Er wird weder " +
            'erneut angelegt noch angenommen; bitte im Member annehmen oder ablehnen (oder ablaufen lassen) und den Lauf ' +
            'wiederholen.'
        )
    }

    if ($WhatIfPreference) {
        if ($work.Count -eq 0) {
            Write-Log -Message "WhatIf: ${memberFqdn}: Es ist kein Request zu senden."
        }
        else {
            Write-Log -Message "WhatIf: ${memberFqdn}: $($work.Count) Request(s) würden im Master angelegt; es wird nichts gesendet:"

            foreach ($item in $work) {
                Write-Log -Message (
                    "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $memberId und " +
                    "tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/$($item.Template.Id) " +
                    "(Template '$($item.Template.DisplayName)', Version $(Get-VersionText -Value $item.Template.Version), " +
                    "$($item.Kind))."
                )
            }

            Write-Log -Message (
                'WhatIf:   Danach würde jeder Request im Member angenommen (PATCH status = accepted; mit Rückfrage je ' +
                'Request, außer mit -Confirm:$false) und die Beziehung im Master bis zum Status active geprüft.'
            )
        }

        $summary = Format-Phase2Count -Count $totals

        if ($problems.Count -gt 0) {
            $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
            $status = 'Failed'
        }
        elseif ($work.Count -gt 0) {
            $message = "WhatIf (Phase 2): $($work.Count) Request(s) würden angelegt und angenommen; es wurde nichts gesendet ($summary)."
            $status = 'Planned'
        }
        else {
            $message = "Phase 2 (WhatIf): Es ist nichts zu senden ($summary)."
            $status = 'Ready'
        }

        return New-Phase2Result -Status $status -Message $message -Count $totals
    }

    $canWrite = $work.Count -gt 0

    if ($canWrite) {
        # Tokens werden nicht erneuert: Beide Sitzungen müssen für Anlegen, Annahme und Prüfung noch lange genug gelten.
        try {
            $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $problems.Add("$($_.Exception.Message) Es wurde kein Request angelegt.")
            $canWrite = $false
        }
    }

    if ($canWrite) {
        $creationParameters = @{
            Work           = $work
            MasterTenantId = $masterId
            MemberTenantId = $memberId
            MemberFqdn     = $memberFqdn
        }
        $creation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Invoke-RequestCreation @creationParameters
        }
        $totals.Current = $totals.Current + $creation.Current

        foreach ($problem in @($creation.Problems)) {
            $problems.Add([string] $problem)
        }

        $sent = @($creation.Sent)

        if ($sent.Count -gt 0) {
            $acceptanceParameters = @{
                Sent           = $sent
                MasterTenantId = $masterId
                MemberTenantId = $memberId
                MemberFqdn     = $memberFqdn
                TimeoutSeconds = $TimeoutSeconds
            }
            $acceptance = Invoke-RequestAcceptance @acceptanceParameters
            $totals.Pending = $totals.Pending + $acceptance.Pending

            foreach ($problem in @($acceptance.Problems)) {
                $problems.Add([string] $problem)
            }

            $accepted = @($acceptance.Accepted)
            $verified = @()
            $unverified = @()

            if ($accepted.Count -gt 0) {
                $confirmParameters = @{
                    Accepted       = $accepted
                    MasterTenantId = $masterId
                    MemberTenantId = $memberId
                    TimeoutSeconds = $TimeoutSeconds
                }

                try {
                    $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                        Confirm-AcceptedRelationship @confirmParameters
                    }
                    $verified = @($confirmation.Verified)
                    $unverified = @($confirmation.Unverified)
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    $problems.Add(
                        "Die Beziehungen konnten im Master nicht geprüft werden: $failure $($accepted.Count) angenommene(r) " +
                        'Request(s) sind unbestätigt.'
                    )
                }
            }

            foreach ($entry in $verified) {
                if ($entry.Kind -eq 'Stale') {
                    $totals.Renewed = $totals.Renewed + 1
                }
                else {
                    $totals.Created = $totals.Created + 1
                }

                Write-Log -Message (
                    "${memberFqdn}: Beziehung zum Template '$($entry.Template.DisplayName)' ist aktiv (Version " +
                    "$(Get-VersionText -Value $entry.ExpectedVersion), $($entry.Kind))."
                )
            }

            foreach ($entry in $unverified) {
                $problems.Add(
                    "Die Beziehung zum Template '$($entry.Template.DisplayName)' ist nach $TimeoutSeconds Sekunden nicht " +
                    "aktiv mit der Version $(Get-VersionText -Value $entry.ExpectedVersion) sichtbar " +
                    '(Propagation-Timeout); der Request wurde angenommen.'
                )
            }
        }
    }

    $summary = Format-Phase2Count -Count $totals

    if ($problems.Count -eq 0) {
        $message = "Phase 2 abgeschlossen: $summary."
        $status = 'Ready'
    }
    else {
        $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
        $status = 'Failed'
    }

    return New-Phase2Result -Status $status -Message $message -Count $totals
}

# ---------------------------------------------------------------------------
# Ablauf
# ---------------------------------------------------------------------------

function Read-GovernanceConfiguration {
    <#
    .SYNOPSIS
        Liest die governanceRelationships.json des Masters und prüft, dass sie zu diesem Master gehört.
    .DESCRIPTION
        governanceTenantPrimaryDomain muss zu -GoverningTenantFqdn passen (ohne Beachtung der Groß-/Kleinschreibung);
        sonst bricht die Funktion mit einer Ausnahme ab. Das geschieht vor jeder Anmeldung. Die Datei wird nur
        gelesen, nie geschrieben; im Lauf wird nichts in JSON gespeichert.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
    $configuredMaster = [string] (Get-SafeProperty -InputObject $configuration -Name 'governanceTenantPrimaryDomain')

    if ($configuredMaster -ne $GoverningTenantFqdn) {
        throw "Die Konfiguration gehört zum Master '$configuredMaster', nicht zu '$GoverningTenantFqdn': $ConfigurationPath"
    }

    return $configuration
}

function Get-TenantGroupList {
    <#
    .SYNOPSIS
        Liest die Tenant-Gruppen tenantGroupBank, tenantGroupInhouse und tenantGroupResource aus der Konfiguration.
    .DESCRIPTION
        Je Gruppe aus $script:TenantGroupPrefixes ein Objekt mit Name, Prefix und Entries (TenantPrimaryDomain und
        TenantId; fehlende Werte sind leer). Fehlt eine Gruppe in der Datei, ist ihre Liste leer. Andere Schlüssel
        tenantGroup* zählen für die Zuordnung zu einem Präfix nicht. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Configuration
    )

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
        Ordnet einen Member anhand der Konfiguration genau einer Tenant-Gruppe und damit seinem Template-Präfix zu.
    .DESCRIPTION
        Der Member wird über tenantPrimaryDomain (ohne Beachtung der Groß-/Kleinschreibung) oder, wenn der Eintrag
        eine tenantId trägt, über die Tenant-ID gefunden. Steht er in genau einer Gruppe, liefert die Funktion
        Gruppe und Präfix. Steht er in mehreren Gruppen oder in keiner, liefert sie eine Fehlermeldung ohne Gruppe:
        Die Zuordnung wird nie geraten. Mehrere Einträge derselben Gruppe zählen als eine Gruppe. Kein Graph-Aufruf.
    .PARAMETER TenantGroup
        Die Gruppen aus Get-TenantGroupList.
    .PARAMETER ConfigurationPath
        Optional. Nur für die Fehlermeldung.
    .OUTPUTS
        PSCustomObject mit Group, Prefix und Error (leer, wenn die Zuordnung eindeutig ist).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [object[]] $TenantGroup,

        [string] $ConfigurationPath = ''
    )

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
        Status: Invited (Phase 1: Einladung im Master bestätigt; Phase 2 lief nicht), Ready (Phase 1 bestätigt, bei
        Phase 2 alle Beziehungen hergestellt und geprüft), Failed oder Planned (nur -WhatIf). RoleUsed ist die Rolle,
        mit der der Member bearbeitet wurde; RoleActivated
        ist $true, wenn das Skript sie aktiviert hat (nicht, wenn sie schon aktiv war). Templates sind die im Master
        ermittelten verwalteten Templates der Tenant-Gruppe des Members (leer, wenn nichts ermittelt wurde);
        TemplateCount ist ihre Anzahl. Created, Renewed, Current, Pending, Orphans und Empty sind die Zählwerte von
        Phase 2 (0, wenn Phase 2 nicht lief): neu angelegte und erneuerte Beziehungen (jeweils nach der Prüfung im
        Master aktiv), aktuelle Beziehungen, offene Requests sowie gemeldete verwaiste und leere Beziehungen.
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

        [string] $Message = '',

        [object[]] $Templates = @(),

        [int] $Created = 0,

        [int] $Renewed = 0,

        [int] $Current = 0,

        [int] $Pending = 0,

        [int] $Orphans = 0,

        [int] $Empty = 0
    )

    $discovered = @($Templates | Where-Object { $null -ne $_ })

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
        Templates        = $discovered
        TemplateCount    = $discovered.Count
        Created          = $Created
        Renewed          = $Renewed
        Current          = $Current
        Pending          = $Pending
        Orphans          = $Orphans
        Empty            = $Empty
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
        PSCustomObject mit MemberFqdn, MemberTenantId, Mode, MasterTenantName, ActiveCount, ManagedCount, Error sowie
        Group, Prefix und Templates (leer; Invoke-TemplateDiscovery füllt sie nach der Modusbestimmung) sowie
        KnownTemplates (leer; alle Templates des Masters, ebenfalls von Invoke-TemplateDiscovery).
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
        Group            = $null
        Prefix           = $null
        Templates        = @()
        KnownTemplates   = @()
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

function Write-TemplatePlan {
    <#
    .SYNOPSIS
        Gibt den Template-Plan eines Members aus: eine Tabelle und die Zählung. Es wird nichts gesendet.
    .DESCRIPTION
        Die Tabelle hat die Spalten Member, Group, Prefix, Template, Version, Tier, Assignments und Applications, je
        verwaltetem Template eine Zeile. Assignments zählt die Einträge von delegatedAdministrationRoleAssignments
        (Rollenzuweisungen), Applications die von multiTenantApplicationsToProvision. Die Tabelle wird ohne die
        Formatierung des Hosts gebaut, damit Konsole und Logdatei
        dieselben Zeilen ohne Steuerzeichen zeigen. Danach folgt die Zählung: verwaltete Templates, ignorierte
        Templates anderer Gruppen, nicht verwaltete Namen mit dem Präfix und das übersprungene Template default.
        Ohne verwaltete Templates entfällt die Tabelle; die Zählung bleibt.
    .PARAMETER Template
        Die verwalteten Templates aus Get-ManagedTemplate.
    .PARAMETER Statistic
        Die Zählwerte aus Get-ManagedTemplate.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [string] $Group,

        [Parameter(Mandatory)]
        [string] $Prefix,

        [object[]] $Template = @(),

        [Parameter(Mandatory)]
        [hashtable] $Statistic
    )

    $columns = @('Member', 'Group', 'Prefix', 'Template', 'Version', 'Tier', 'Assignments', 'Applications')
    $numeric = @('Version', 'Tier', 'Assignments', 'Applications')
    $rows = @(
        foreach ($item in $Template) {
            [pscustomobject]@{
                Member       = $Member
                Group        = $Group
                Prefix       = $Prefix
                Template     = [string] $item.DisplayName
                Version      = [string] $item.Version
                Tier         = [string] $item.Tier
                Assignments  = [string] $item.RoleCount
                Applications = [string] $item.ApplicationCount
            }
        }
    )

    Write-Log -Message "Template-Plan für ${Member} (Gruppe $Group, Präfix ${Prefix}); es wird nichts gesendet:"

    if ($rows.Count -gt 0) {
        $width = @{}

        foreach ($column in $columns) {
            $width[$column] = $column.Length

            foreach ($row in $rows) {
                $width[$column] = [Math]::Max($width[$column], ([string] $row.$column).Length)
            }
        }

        $formatRow = {
            param([object] $Row)

            $cells = foreach ($column in $columns) {
                $text = [string] $Row.$column

                if ($numeric -contains $column) { $text.PadLeft($width[$column]) } else { $text.PadRight($width[$column]) }
            }

            ($cells -join ' ').TrimEnd()
        }
        $headerRow = [pscustomobject]@{
            Member       = 'Member'
            Group        = 'Group'
            Prefix       = 'Prefix'
            Template     = 'Template'
            Version      = 'Version'
            Tier         = 'Tier'
            Assignments  = 'Assignments'
            Applications = 'Applications'
        }

        Write-Log -Message (& $formatRow $headerRow)
        Write-Log -Message (@($columns | ForEach-Object { '-' * $width[$_] }) -join ' ')

        foreach ($row in $rows) {
            Write-Log -Message (& $formatRow $row)
        }
    }

    Write-Log -Message (
        "Templates im Master für Präfix ${Prefix}: verwaltet: $($Statistic.Managed), " +
        "ignoriert (andere Gruppen): $($Statistic.OtherGroup), " +
        "nicht verwaltet (Name mit Präfix): $($Statistic.UnmanagedPrefix), " +
        "default übersprungen: $($Statistic.DefaultSkipped)."
    )
}

function Invoke-TemplateDiscovery {
    <#
    .SYNOPSIS
        Phase 2, nur lesend: Ermittelt im Master die verwalteten Templates der Tenant-Gruppe jedes Members und gibt
        den Plan aus.
    .DESCRIPTION
        Läuft in der Master-Sitzung, nachdem Master-Phase und Modusbestimmung abgeschlossen sind und bevor sich ein
        Member anmeldet. Der Modus (onboarding oder reconciliation) spielt keine Rolle. Je Member ohne bestehenden
        Fehler:
          1. Gruppe und Präfix stammen aus -Assignment (Resolve-MemberTenantGroup). Ist die Zuordnung nicht
             eindeutig, ist der Member Failed (Error im Plan) und meldet sich nie an.
          2. Die Templates der Gruppe werden je Präfix einmal gelesen (Get-ManagedTemplate) und für alle Member der
             Gruppe verwendet.
          3. Je Member folgen Tabelle und Zählung (Write-TemplatePlan). Hat die Gruppe keine verwalteten Templates,
             ist der Member Failed mit dem Hinweis, zuerst New-GovernancePolicyTemplate.ps1 auszuführen.
        Die Funktion sendet nichts: Alle Graph-Aufrufe sind GET, auch unter -WhatIf. Ein Lesefehler im Master löst
        eine Ausnahme aus; der Aufrufer beendet dann den Lauf vor dem ersten Member. Die Funktion ändert die Pläne:
        Group, Prefix, Templates, KnownTemplates (alle Templates des Masters mit Id und Anzeigename, auch die anderer
        Gruppen und default; Phase 2 trennt damit verwaiste Beziehungen von Beziehungen zu Templates anderer Gruppen)
        und gegebenenfalls Error.
    .PARAMETER Plan
        Die Pläne aus Initialize-MasterPhase (Get-MemberPlan).
    .PARAMETER Assignment
        Je Member-FQDN das Ergebnis von Resolve-MemberTenantGroup (Group, Prefix, Error).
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

        if ($discovery.Template.Count -eq 0) {
            $memberPlan.Error = (
                "Für die Tenant-Gruppe $group (Präfix $prefix) wurden keine Templates gefunden. " +
                'Zuerst New-GovernancePolicyTemplate.ps1 ausführen.'
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $($memberPlan.Error)"
            continue
        }

        $memberPlan.Templates = $discovery.Template
    }
}

function Invoke-MemberPhase1 {
    <#
    .SYNOPSIS
        Phase 1 in der offenen Member-Sitzung (Anmeldung, Rolle, Einladung, Bestätigung im Master) und anschließend Phase 2.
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
          5. Phase 2 (Invoke-MemberPhase2) in derselben Member-Sitzung, ohne zweite Anmeldung: Abgleich, Requests
             anlegen, annehmen und prüfen. Status und Meldung ersetzt dann das Ergebnis von Phase 2. Ohne verwaltete
             Templates (kein -ConfigurationPath) entfällt Phase 2, und das Ergebnis von Phase 1 bleibt.
    .OUTPUTS
        PSCustomObject mit Status, InvitationId, InvitationReused, Message und Phase2 (das Ergebnis von
        Invoke-MemberPhase2 oder $null). Rolle und Dauer ergänzt Invoke-MemberWorkflow.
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
            Message          = (
                'Anmeldung und Rolle im Member bestätigt (keine Einladung nötig); ohne -ConfigurationPath entfällt ' +
                'Phase 2 (Request und Annahme).'
            )
            Phase2           = $null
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
            Message          = 'Einladung im Master bestätigt; ohne -ConfigurationPath entfällt Phase 2 (Request und Annahme).'
            Phase2           = $null
        }
    }

    # Phase 2 (Abgleich, Request und Annahme) läuft in derselben offenen Member-Sitzung, ohne zweite Anmeldung des
    # Members. Ohne verwaltete Templates (kein -ConfigurationPath) liefert sie $null, und das Ergebnis von Phase 1 bleibt.
    $phase2Parameters = @{
        MemberSession  = $MemberSession
        MasterSession  = $MasterSession
        Plan           = $Plan
        TimeoutSeconds = $TimeoutSeconds
    }
    $phase2 = Invoke-MemberPhase2 @phase2Parameters

    if ($null -ne $phase2) {
        $outcome.Status = $phase2.Status
        $outcome.Message = $phase2.Message
        $outcome.Phase2 = $phase2
    }

    return $outcome
}

function Invoke-MemberWorkflow {
    <#
    .SYNOPSIS
        Bearbeitet einen Member in einer eigenen Sitzung und liefert immer ein Ergebnisobjekt, auch bei Fehlern.
    .DESCRIPTION
        Prüft vor der Anmeldung die Restlaufzeit des Master-Tokens (mindestens 15 Minuten), legt die Member-Sitzung
        an und führt Invoke-MemberPhase1 innerhalb von Use-GovernanceSession aus; darin läuft auch Phase 2 (Abgleich,
        Request, Annahme), und die Zählwerte von Phase 2 stehen im Ergebnis. Die Member-Sitzung bleibt offen,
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
            Templates        = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
        }
        $phase2 = Get-SafeProperty -InputObject $outcome -Name 'Phase2'

        if ($null -ne $phase2) {
            $resultParameters.Created = $phase2.Created
            $resultParameters.Renewed = $phase2.Renewed
            $resultParameters.Current = $phase2.Current
            $resultParameters.Pending = $phase2.Pending
            $resultParameters.Orphans = $phase2.Orphans
            $resultParameters.Empty = $phase2.Empty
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
            Templates     = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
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
        Führt Phase 1 und, mit -ConfigurationPath, Phase 2 für alle Member in einem Lauf aus und liefert je Member ein
        Ergebnisobjekt.
    .DESCRIPTION
        Ablauf: höchstens 20 Member und gültige Tenant-Bezeichner prüfen; mit -ConfigurationPath die Konfiguration
        lesen und prüfen, dass sie zum Master gehört (sonst Abbruch vor jeder Auflösung und Anmeldung); die
        Tenant-IDs auflösen (Master zuerst) und die Tenant-Gruppe jedes Members aus der Konfiguration bestimmen; die
        Engine starten (im finally-Block gestoppt und freigegeben); die Master-Phase ausführen
        (Initialize-MasterPhase); mit -ConfigurationPath danach die Templates der Tenant-Gruppen im Master ermitteln
        (Invoke-TemplateDiscovery, nur lesend); danach die Member nacheinander (Invoke-MemberWorkflow). Ein Fehler in
        der Master-Phase bricht den Lauf vor dem ersten Member mit einer Ausnahme ab, ebenso ein Lesefehler bei der
        Template-Ermittlung. Ein Fehler bei einem Member macht nur diesen Member zu Failed; der Stapel läuft weiter.

        Phase 2 (nur mit -ConfigurationPath): Ohne die Konfiguration ist die Tenant-Gruppe der Member nicht
        bestimmbar; Template-Ermittlung, Request und Annahme entfallen dann, und das Log nennt den Grund. Mit der
        Konfiguration ist ein Member ohne eindeutige Tenant-Gruppe oder ohne verwaltete Templates seiner Gruppe Failed
        und wird nicht angemeldet. Jeder andere Member durchläuft nach Phase 1 in seiner offenen Sitzung den Abgleich
        seiner Beziehungen mit den Templates, legt die Requests für fehlende und veraltete Templates im Master an,
        nimmt sie im Member an (mit Rückfrage je Request, außer mit -Confirm:$false) und prüft die Beziehungen im
        Master (Invoke-MemberPhase2). Verwaiste und leere Beziehungen werden nur gemeldet; nichts wird terminiert.

        Unter -WhatIf erfolgen nur Anmeldungen und lesende Aufrufe. Eine nur berechtigte Rolle wird nicht
        aktiviert (Status Planned), es wird keine Einladung gesendet, und es werden keine Requests angelegt oder
        angenommen: Das Log nennt, was gesendet würde (Status Planned, wenn Requests anstehen). Eine vorhandene
        gültige Einladung wird bestätigt, ein Member ohne anstehende Requests ist Ready. Ist die Master-Rolle nur
        berechtigt, sind Modus, Einladungseinstellung und Templates nicht lesbar: Alle Member sind dann Planned (ein
        Member ohne eindeutige Tenant-Gruppe Failed), und kein Member wird angemeldet.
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

        [string] $ConfigurationPath = '',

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
    Write-Log -Message "Governance-Handshake: Master $GoverningTenantFqdn, $(@($GovernedTenantFqdn).Count) Member."

    # Die Konfiguration wird vor jeder Auflösung und Anmeldung gelesen: Gehört sie nicht zum Master, endet der Lauf hier.
    $tenantGroups = $null

    if ($ConfigurationPath) {
        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    }
    else {
        Write-Log -Message (
            'Phase 2 (Template-Ermittlung) entfällt in diesem Lauf: Ohne -ConfigurationPath ist die Zuordnung der ' +
            'Member zu einer Tenant-Gruppe und damit das Template-Präfix nicht bestimmbar. Damit entfallen auch Request ' +
            'und Annahme; es läuft nur Phase 1 (Einladung).'
        )
    }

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

    # Tenant-Gruppe und Präfix je Member: nur aus der Konfiguration, ohne Aufruf. Einen Fehler setzt später
    # Invoke-TemplateDiscovery als Fehler des Members.
    $assignments = @{}

    if ($null -ne $tenantGroups) {
        foreach ($entry in $members) {
            $assignmentParameters = @{
                MemberFqdn        = $entry.Fqdn
                MemberTenantId    = $entry.TenantId
                TenantGroup       = $tenantGroups
                ConfigurationPath = $ConfigurationPath
            }
            $assignments[$entry.Fqdn] = Resolve-MemberTenantGroup @assignmentParameters
        }
    }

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

            if ($null -ne $tenantGroups) {
                Write-Log -Message (
                    'WhatIf: Aus demselben Grund entfällt die Template-Ermittlung im Master; geprüft wird nur, ob jeder ' +
                    'Member genau einer Tenant-Gruppe der Konfiguration angehört.'
                )
            }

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

                if ($assignments.ContainsKey($entry.Fqdn) -and $assignments[$entry.Fqdn].Error) {
                    $groupError = [string] $assignments[$entry.Fqdn].Error
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $groupError))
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
            # Phase 2, nur lesend: Die Templates der Tenant-Gruppen kommen aus dem Master, bevor sich ein Member anmeldet.
            if ($null -ne $tenantGroups) {
                try {
                    $discoveryParameters = @{
                        Plan       = @($masterPhase.Plans)
                        Assignment = $assignments
                    }
                    $null = Use-GovernanceSession -Session $masterPhase.Session -ScriptBlock {
                        Invoke-TemplateDiscovery @discoveryParameters
                    }
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: Die Template-Ermittlung ist fehlgeschlagen: $failure"

                    throw (
                        "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': Die " +
                        "Templates konnten nicht gelesen werden: $failure"
                    )
                }
            }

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
                    $failedParameters = @{
                        Member    = $plan.MemberFqdn
                        Mode      = [string] $plan.Mode
                        Status    = 'Failed'
                        Message   = $failure
                        Templates = @(Get-SafeArray -InputObject $plan -Name 'Templates')
                    }
                    $results.Add((New-MemberResult @failedParameters))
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

    if ($null -ne $tenantGroups) {
        Write-Log -Message "Phase 1 und 2 abgeschlossen: $summary."
    }
    else {
        Write-Log -Message "Phase 1 abgeschlossen: $summary. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath."
    }

    if ($WhatIfPreference) {
        Write-Log -Message (
            'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt; keine Rolle aktiviert, keine Einladung ' +
            'gesendet, keine Requests angelegt oder angenommen.'
        )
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
    ConfigurationPath             = $ConfigurationPath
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
