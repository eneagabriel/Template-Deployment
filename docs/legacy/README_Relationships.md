# Governance Relationships

Das Skript `Invoke-GovernanceHandshake.ps1` baut den Handshake zwischen einem **Master** (Governing Tenant) und einem oder mehreren **Membern** (Governed Tenants) auf und hält ihn aktuell. Ein Skript, ein Terminal, eine Engine. Es gibt kein zweites Fenster und keine Statusdateien; Tokens bleiben im Arbeitsspeicher.

```text
1. Member -> Master   Governance-Einladung senden
2. Master -> Member   je verwaltetem Template einen Governance Request senden
3. Member             Requests annehmen, je Template besteht eine aktive Beziehung
```

Die Hilfe des Skripts ist die maßgebliche Beschreibung aller Parameter: `Get-Help .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -Full`

## Inhalt

- [Grundregeln](#grundregeln)
- [Voraussetzungen](#voraussetzungen)
- [Schnellstart](#schnellstart)
- [Parameter](#parameter)
- [Konfigurationsdatei](#konfigurationsdatei)
- [Ablauf](#ablauf)
- [Anmeldungen und Rollen](#anmeldungen-und-rollen)
- [Ergebnis lesen](#ergebnis-lesen)
- [Prüfen in Microsoft Graph](#prüfen-in-microsoft-graph)
- [Berechtigungen und API-Versionen](#berechtigungen-und-api-versionen)
- [Fehlersuche](#fehlersuche)
- [Grenzen](#grenzen)
- [Getestet und nicht getestet](#getestet-und-nicht-getestet)
- [Offene Entscheidungen](#offene-entscheidungen)

## Grundregeln

Diese Regeln wurden live bestätigt und bestimmen den Abgleich.

| Regel | Folge für das Skript |
| --- | --- |
| Eine Einladung trägt mehrere Requests. | Ein Member sendet eine Einladung; der Master antwortet mit einem Request je Template. |
| Pro Template gibt es zwischen zwei Tenants höchstens eine Beziehung. | Ein zweiter Request für dasselbe Template wird von Microsoft abgelehnt. |
| Die `policyId` der Beziehung ist die ID des Templates. | Die Zuordnung läuft nur über die Template-ID. Nichts wird in JSON gespeichert. |
| Ein Request ändert die Version des Templates nicht, nur eine Bearbeitung des Templates. | Version der Beziehung ungleich Version des Templates bedeutet: neuer Request. |
| Die Beziehung speichert einen Snapshot des Templates. | Eine Änderung am Template wirkt im Member erst, wenn der neue Request angenommen wurde. Das gilt auch für entfernte Rollen. |
| Ein Update erhält die Beziehungs-ID. | Die ID bleibt gleich, nur die Version im Snapshot steigt. |
| Das Löschen eines Templates ändert die Beziehung nicht. | Eine Beziehung ohne Template ist verwaist (Orphan) und muss aktiv beendet werden. |

## Voraussetzungen

- **PowerShell 7.6 oder neuer in `pwsh`, nicht in `powershell.exe`.** Windows PowerShell 5.1 lehnt das Skript sofort mit `ScriptRequiresUnmatchedPSVersion` ab. Version prüfen: `$PSVersionTable.PSVersion`.
- **Ein Arbeitsplatz mit Browser.** Jede Anmeldung öffnet den Systembrowser. Eine unbeaufsichtigte Ausführung gibt es nicht.
- **Das gebaute Modul der AzureApiEngine.** Lennart stellt es bereit; das Skript baut und lädt nichts herunter. Der Ordner muss `AzureApiEngine.psd1`, `AzureApiEngine.dll`, `Microsoft.Identity.Client.dll` und `Microsoft.IdentityModel.Abstractions.dll` enthalten. Standardort: `governanceRelationships\AzureApiEngine` neben dem Skript (anderer Ort: `-EngineModulePath`). Der Ordner gehört nicht ins Repository. Heruntergeladene Dateien einmal freigeben: `Get-ChildItem .\governanceRelationships\AzureApiEngine -Recurse -File | Unblock-File`
- **Administratoreinwilligung.** Atruvia erteilt sie je Tenant vorab für die Anwendung *Microsoft Graph Command Line Tools* (siehe [Scopes](#berechtigungen-und-api-versionen)). Das Skript fordert sie nicht an und erteilt sie nicht. Fehlt ein Scope, stoppt es mit Tenant, Konto und Scope.
- **Rollen.** Je Tenant ein Konto mit **Tenant Governance Administrator** oder **Global Administrator**, aktiv oder in PIM berechtigt (eligible). Das Skript wählt die Rolle selbst (siehe [Anmeldungen und Rollen](#anmeldungen-und-rollen)). Es gibt keinen Rollen-Parameter.
- **Einladungen im Master.** `canReceiveInvitations` muss `true` sein (Standard: aus). Das Skript liest die Einstellung und ändert sie nicht. Nötig für Member im Modus onboarding.
- **Templates im Master.** Je Tenant-Gruppe mindestens ein Template `<Präfix>-Tier<n>-<nn>`. Sie entstehen mit `New-GovernancePolicyTemplate.ps1 -TenantGroup <Präfix>` (siehe [governanceTemplates](../governanceTemplates/README.md)). Ohne Template ist der Member Failed.

## Schnellstart

Alles in `pwsh`, im Repository-Root.

```powershell
$PSVersionTable.PSVersion            # 7.6 oder neuer
Set-Location '<Pfad zum Repository>'

$params = @{
    GoverningTenantFqdn = '<master>.onmicrosoft.com'
    ConfigurationPath   = '.\governanceRelationships\<master>.onmicrosoft.com\governanceRelationships.json'
}
```

Vorschau (nur Anmeldungen und lesende Aufrufe, nichts wird geschrieben):

```powershell
.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf
```

Lauf (vor jeder Annahme eines Requests fragt das Skript nach):

```powershell
$results = .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
$results | Format-Table Member, Status, Mode, RoleUsed, Created, Renewed, Current, Pending, Orphans, Empty
$results | Where-Object Status -eq 'Failed' | Format-List Member, Message
```

Exitcode (frischer Prozess; in einer laufenden Sitzung ist `$LASTEXITCODE` nicht verlässlich, dort entscheidet `Status`):

```powershell
pwsh -NoProfile -File .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
$LASTEXITCODE                        # 0: kein Member Failed; 1: mindestens ein Member Failed oder Fehler im Master
```

Hinweise:

- **Eine Vorschau mit nur berechtigter Master-Rolle sagt wenig.** Das Skript aktiviert unter `-WhatIf` keine Rolle und kann dann weder Modus noch Templates lesen. Für eine aussagekräftige Vorschau die Rolle vorher im Entra Admin Center aktivieren.
- **Jeder Lauf meldet neu an.** Die Engine entsteht beim Start und endet mit dem Lauf; es bleibt kein Token zurück. Mehrere Member gehören deshalb in einen Lauf.
- **Ein Lauf je Terminal-Sitzung.** Nach einem Modul-Austausch ein neues `pwsh` starten, weil .NET eine geladene DLL nicht freigibt.

Erwartete Ausgabe bei einem neuen Member (gekürzt):

```text
Signed in as <konto> in <tenant-id>
Rolle 'Tenant Governance Administrator' ... bereits aktiv ... und wird verwendet.
<member>: Tenant-ID <id>, Modus onboarding.
Template-Plan für <member> (Gruppe tenantGroupBank, Präfix Bnk) ...
Abgleich für <member>: Missing 1, Stale 0, Current 0, PendingRequest 0, Orphan 0, Empty 0, OtherGroup 0.
Request <id> für 'Bnk-Tier1-01' angelegt.
Request <id> für 'Bnk-Tier1-01' angenommen.
Beziehung zum Template 'Bnk-Tier1-01' ist aktiv (Version 1, Missing).

Member   Status  InvitationId  Duration
------   ------  ------------  --------
<member> Ready   <id>          00:00:54
```

## Parameter

| Parameter | Pflicht | Bedeutung |
| --- | --- | --- |
| `-GoverningTenantFqdn` | ja | Master (FQDN oder Tenant-GUID). |
| `-GovernedTenantFqdn` | ja, ohne `-ConfigurationPath` | Ein oder mehrere Member. Zusammen mit `-ConfigurationPath` wählt er Member aus der Konfiguration aus; sie müssen dort stehen. |
| `-ConfigurationPath` | nein | Konfigurationsdatei des Masters (siehe [Konfigurationsdatei](#konfigurationsdatei)). **Ohne sie läuft nur Phase 1**, weil die Tenant-Gruppe eines Members nicht bestimmbar ist. |
| `-EngineModulePath` | nein | Ordner oder `.psd1` der AzureApiEngine. Standard: `governanceRelationships\AzureApiEngine` neben dem Skript. |
| `-RoleActivationDurationMinutes` | nein | Dauer einer **vom Skript** ausgelösten PIM-Aktivierung, 30 bis 1440 Minuten. Ohne Wirkung, wenn die Rolle schon aktiv ist. Die ExpirationRule des Tenants setzt das echte Maximum. Der Standardwert im Skript beträgt derzeit **60** Minuten (in den Läufen beobachtet); die Atruvia-Vorgabe sind 2 Stunden (120) und ist noch nicht übernommen. |
| `-RoleActivationJustification` | nein | Begründung für die PIM-Aktivierung, nur nötig bei aktivierter Justification-Regel. |
| `-RoleActivationTicketNumber`, `-RoleActivationTicketSystem` | nein | Ticketangaben, nur nötig bei aktivierter Ticketing-Regel. |
| `-TimeoutMinutes` | nein | Standard 10 (1 bis 240). Wartezeit je Wartevorgang, etwa bis die Einladung im Master oder ein Request im Member sichtbar ist. Verlängert keine Token. |
| `-LogPath` | nein | UTF-8-Logdatei, wird fortgeschrieben (UTC). Enthält Tenants, IDs und Konten, nie Tokens. Das Verzeichnis muss existieren. |
| `-WhatIf`, `-Confirm` | nein | `-WhatIf`: nur Anmeldungen und lesende Aufrufe. `-Confirm:$false` unterdrückt die Rückfrage vor jeder Annahme. |

Es gibt keinen Parameter für Rolle, Login-Hint oder Gerätecode.

## Konfigurationsdatei

Pro Master eine Datei `governanceRelationships\<master>\governanceRelationships.json`. Sie liefert, was Microsoft Graph nicht liefern kann: **welche Member** es gibt und **zu welcher Tenant-Gruppe** jeder gehört. Atruvia pflegt sie.

```json
{
    "iamStage": "Entwicklung",
    "governanceTenantPrimaryDomain": "<master>.onmicrosoft.com",
    "governanceTenantId": "",
    "tenantGroupBank": [
        { "tenantPrimaryDomain": "<member-a>.onmicrosoft.com", "tenantId": "" }
    ],
    "tenantGroupInhouse": [],
    "tenantGroupResource": []
}
```

| Feld | Bedeutung |
| --- | --- |
| `governanceTenantPrimaryDomain` | Der Master. Muss zu `-GoverningTenantFqdn` passen, sonst endet der Lauf vor jeder Anmeldung. |
| `tenantGroupBank`, `tenantGroupInhouse`, `tenantGroupResource` | Die drei Gruppen mit ihren Membern. Alle drei Schlüssel müssen vorhanden sein, Listen dürfen leer sein. |
| `tenantPrimaryDomain` | Domain des Members, ohne Beachtung der Groß-/Kleinschreibung. |
| `tenantId`, `governanceTenantId`, `iamStage` | Werden nicht benötigt. IDs ermittelt das Skript zur Laufzeit. |

Die Gruppe bestimmt das Template-Präfix:

| Gruppe | Präfix | Beispiel-Template |
| --- | --- | --- |
| `tenantGroupBank` | `Bnk` | `Bnk-Tier0-01` |
| `tenantGroupInhouse` | `Atr` | `Atr-Tier1-02` |
| `tenantGroupResource` | `Rss` | `Rss-Tier0-01` |

Ein Member gehört genau einer Gruppe an. Steht er in mehreren oder in keiner, ist er Failed; die Gruppe wird nie geraten. Das Template-Skript legt standardmäßig nur `Bnk` an; `Atr` und `Rss` entstehen nur mit `-TenantGroup`.

## Ablauf

Alle Schritte laufen in einem Prozess. Die Sitzung des Members bleibt bis zum Ende seiner Phase offen, damit Request und Annahme keine zweite Anmeldung brauchen.

**Master**

1. Parameter und Konfiguration prüfen, Tenant-IDs auflösen, Engine starten.
2. Am Master anmelden. Vor dem ersten Graph-Aufruf prüft das Skript Tenant, delegierten Tokentyp und Scopes und gibt `Signed in as <konto> in <tenant-id>` aus.
3. Rolle wählen und bei Bedarf aktivieren (siehe unten).
4. Je Member den Modus bestimmen (nur lesend): besteht mindestens eine aktive Beziehung (ohne `addOnTenant`), ist es **reconciliation**, sonst **onboarding**.
5. Im Modus onboarding `canReceiveInvitations` prüfen; ist es aus, endet der Lauf vor dem ersten Member.
6. Mit `-ConfigurationPath`: Gruppe und Präfix je Member bestimmen, die verwalteten Templates aus Graph lesen und als Tabelle ausgeben. Ein Member ohne eindeutige Gruppe oder ohne Template ist Failed und wird nie angemeldet.

**Je Member** (nacheinander, Fehler stoppen den Stapel nicht)

1. Am Member anmelden, prüfen, Rolle wählen und bei Bedarf aktivieren.
2. Onboarding: eine gültige Einladung wiederverwenden, sonst senden. Der Master bestätigt sie in Graph (Backoff bei Propagation).
3. **Abgleich** je verwaltetem Template:

| Klasse | Bedingung | Aktion |
| --- | --- | --- |
| Missing | keine aktive Beziehung mit dieser `policyId` | Request anlegen |
| Stale | Beziehung vorhanden, Version ungleich Version des Templates (als Zahlen) | neuen Request anlegen |
| Current | gleiche Version | nichts |
| PendingRequest | für das Template liegt schon ein offener Request vor | keinen weiteren anlegen, Member ist Failed |

Nur gemeldet, nie bearbeitet:

| Klasse | Bedingung | Ausgabe |
| --- | --- | --- |
| Orphan | Beziehung, deren `policyId` zu keinem Template passt | WARNING in Konsole und Log |
| Empty | Beziehung zu einem Template ohne Rollenzuweisungen und Anwendungen | WARNING in Konsole und Log |
| OtherGroup | Beziehung zu einem Template einer anderen Gruppe oder mit nicht verwaltetem Namen | Hinweis ohne Warnung |

Die Beziehung zum Template `default` und Beziehungen mit `createdType = addOnTenant` zählen nie. Ein leeres Template ohne Beziehung wird nicht angefordert.

4. **Requests anlegen (Master).** Ein `POST governanceRequests` je Missing oder Stale Template, nacheinander. Der Schlüssel für das Template ist in v1.0 `tenantGovernancePolicyTemplate@odata.bind`. **Live lehnte v1.0 ihn ab** (`Invalid bind property name`); der einmalige Rückfall auf beta mit `governancePolicyTemplate@odata.bind` funktionierte. Das Log nennt den Rückfall als WARN. Lehnt Graph ab, weil für das Template schon eine aktive Beziehung besteht, zählt das Template als Current.
5. **Annehmen (Member).** Das Skript wartet, bis die angelegten Requests im Member sichtbar sind, ordnet sie über die Request-ID und die `policyId` zu, zeigt den Snapshot (Template, Anzahl der Rollenzuweisungen und Anwendungen, Rollennamen) und sendet `PATCH status = accepted`. Es fragt vor **jeder** Annahme nach (`ConfirmImpact High`): Die Annahme gewährt dem Master Rollen im Member-Tenant. Im Menü bedeutet `A` „Ja, alle“ und gilt für alle weiteren Rückfragen des Laufs; bei mehreren Requests deshalb mit `J` einzeln bestätigen. Angenommen werden nur Requests, die dieser Lauf angelegt hat.
6. **Prüfen (Master).** Das Skript liest die Beziehungen mit Backoff, bis zu jedem angenommenen Request eine aktive Beziehung mit erwarteter `policyId` und Version besteht. Erst dann zählt sie als Created (war Missing) oder Renewed (war Stale).

Der Member ist **Ready**, wenn alles gelang, sonst **Failed**. Vor dem ersten Schreibzugriff müssen beide Tokens noch mindestens 5 Minuten gelten.

Das Skript terminiert nichts. Es sendet nur GET sowie POST (Einladung, PIM-Aktivierung, Request) und PATCH (Annahme).

## Anmeldungen und Rollen

Das Skript gibt kein Konto vor. Im Browser das Konto des genannten Tenants wählen und die Anmeldung vollständig abschließen (MFA). Das Fenster kann hinter anderen Fenstern liegen. Ein Konto im falschen Tenant stoppt diesen Tenant vor dem ersten Graph-Aufruf. Bei einer zweiten Anmeldung muss dasselbe Konto verwendet werden.

**Rollenwahl, je Tenant in fester Reihenfolge** (Master und Member gleich):

1. Tenant Governance Administrator, bereits aktiv: wird verwendet.
2. Tenant Governance Administrator, eligible: wird aktiviert.
3. Global Administrator, bereits aktiv: wird verwendet, mit WARNING.
4. Global Administrator, eligible: wird aktiviert, mit WARNING.
5. Keine davon: Abbruch mit Konto, Tenant und beiden Rollennamen.

Global Administrator ist nur der Rückfall. Dass er die Schreibaufrufe (Einladung, Annahme) ohne Tenant-Governance-Rolle ausführen darf, ist nicht live belegt.

**Anzahl der Anmeldungen je Tenant**

| Ausgangslage | Anmeldungen |
| --- | --- |
| Rolle ist schon aktiv und im Token | 1 |
| Rolle ist nur berechtigt (eligible) | 2 |

Ein Token enthält nur Rollen, die bei seiner Ausstellung aktiv waren (Claim `wids`). Nach einer Aktivierung durch das Skript fehlt die Rolle im gehaltenen Token. Das Skript meldet dann ein zweites Mal an und prüft, dass `wids` die Rolle enthält. Beispiel: Ein Master und ein Member, beide nur berechtigt: 4 Anmeldungen. Wer die Rolle vorher im Entra Admin Center aktiviert, braucht je Tenant eine.

**Laufzeit.** Tokens halten 60 bis 90 Minuten und werden nicht erneuert. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben; maßgeblich ist das frühere Ende von Token und aktiver Rolle. Eine aktivierte Rolle wird am Ende nicht deaktiviert. Höchstens 20 Member je Lauf; mehr stoppt vor jeder Anmeldung.

## Ergebnis lesen

| Status | Bedeutung | Nächster Schritt |
| --- | --- | --- |
| Invited | Einladung im Master bestätigt. Nur ohne `-ConfigurationPath`; Phase 2 lief nicht. | Lauf mit `-ConfigurationPath`. |
| Ready | Mit `-ConfigurationPath`: alle verwalteten Templates sind hergestellt oder aktuell. Ohne: eine aktive Beziehung besteht, Anmeldung und Rolle sind bestätigt. | Keiner. |
| Planned | Nur mit `-WhatIf`: hier würde das Skript schreiben. | Lauf ohne `-WhatIf`. |
| Failed | Fehler bei genau diesem Member. Meldung in der Konsole und in `Message`. | Ursache beheben, Member erneut starten. |

Zählwerte je Member: `Created` und `Renewed` (erst nach der Prüfung), `Current`, `Pending` (offene Requests), `Orphans`, `Empty`. `Templates` und `TemplateCount` zeigen die ermittelten Templates. `RoleUsed` und `RoleActivated` nennen die verwendete Rolle und ob das Skript sie aktiviert hat.

Ein erneuter Lauf ist gefahrlos, auch nach einem Abbruch: Es bleibt kein lokaler Zustand zurück. Hergestellte Templates sind Current und werden nicht erneut angefordert. Fehlgeschlagene Member lassen sich allein wiederholen: `-GovernedTenantFqdn` nennt nur diese Member.

## Prüfen in Microsoft Graph

Unabhängig vom Skript, im Master (Graph Explorer oder `Invoke-MgGraphRequest`):

```text
GET https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRelationships?$filter=status eq 'active'
GET https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates?$select=id,displayName,version
GET https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceInvitations
```

Erwartet: je verwaltetem Template eine aktive Beziehung, deren `policySnapshot.policyId` die Template-ID und deren `policySnapshot.version` die Version des Templates ist. Die Version ist in der Beziehung eine Zahl, im Template ein Text. Dafür braucht das Konto den Scope `TenantGovernance-Relationship.Read.All`.

## Berechtigungen und API-Versionen

Alle Berechtigungen sind delegiert. Es gibt keine App-Registrierung und kein Secret. Die Anwendung ist *Microsoft Graph Command Line Tools* (`14d82eec-204b-4c2f-b7e8-296a70dab67e`).

| Tenant | Scopes, die das Token enthalten muss |
| --- | --- |
| Master | `TenantGovernance-Setting.Read.All`, `TenantGovernance-Invitation.Read.All`, `TenantGovernance-Relationship.Read.All`, `TenantGovernance-Request.ReadWrite.All`, `TenantGovernance-PolicyTemplate.Read.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` |
| Member | `TenantGovernance-Invitation.ReadWrite.All`, `TenantGovernance-Request.ReadWrite.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` |

`RoleAssignmentSchedule.ReadWrite.Directory` beschreibt Entra als Lesen, Aktualisieren und Löschen aktiver Rollenzuweisungen. Das Skript nutzt es nur für die Prüfung der aktiven Rolle und für `selfActivate`.

| Aufruf | Version | Tenant |
| --- | --- | --- |
| `GET /me` | v1.0 | Master, Member |
| `GET .../roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `GET .../roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `POST /roleManagement/directory/roleAssignmentScheduleRequests` (selfActivate) | v1.0 | Master, Member |
| `GET /directory/tenantGovernance/settings` | v1.0 | Master |
| `GET .../governanceRelationships`, `GET .../governancePolicyTemplates` | v1.0 | Master |
| `GET`, `POST .../governanceInvitations` | v1.0 | Master (GET), Member (GET, POST) |
| `GET .../governanceRequests` | v1.0 | Master, Member |
| `POST .../governanceRequests` | v1.0, Rückfall beta | Master |
| `PATCH .../governanceRequests/{id}` (accepted) | v1.0 | Member |

Beta kommt nur beim Anlegen eines Requests vor und war in allen Läufen nötig: v1.0 antwortete jedes Mal mit `400 Invalid bind property name tenantGovernancePolicyTemplate`, der Rückfall auf beta war jedes Mal erfolgreich. Die Verwendung von beta in Produktivumgebungen unterstützt Microsoft nicht.

**Transport.** Alle Graph-Aufrufe laufen über die AzureApiEngine (eine Funktion, `Invoke-Graph`). Sie hält mehrere Tenant-Tokens im selben Prozess und liefert nach der Rollenaktivierung per zweiter Anmeldung ein Token mit der Rolle. Mit Lennart abgestimmt (Daily 23.11.), die schriftliche Bestätigung steht aus.

Wiederholt werden HTTP 429, `Group <id> does not exist`, HTTP 404 beim Lesen von Einladungen und Requests (Propagation) und einmalig HTTP 403 nach einer Rollenaktivierung (Wartezeit 4, 8, 16, danach 30 Sekunden, höchstens 7 Versuche). **HTTP 502, 503 und 504 werden nicht wiederholt**; `Retry-After` wird nicht ausgewertet.

## Fehlersuche

| Meldung (Auszug) | Ursache | Maßnahme |
| --- | --- | --- |
| `ScriptRequiresUnmatchedPSVersion` | In `powershell.exe` gestartet. | `pwsh` starten. |
| Engine-Modul nicht gefunden oder Datei fehlt | Modulordner fehlt oder ist unvollständig. | Modul von Lennart nach `governanceRelationships\AzureApiEngine` legen oder `-EngineModulePath` angeben. `Unblock-File` ausführen. |
| Modul „bereits geladen" oder Type-Data-Fehler | Zweiter Lauf im selben Terminal nach einem Modulwechsel. | Neues `pwsh` starten. |
| `Sign-in did not complete for <tenant>` | Anmeldung abgebrochen oder Fenster verdeckt; auch bei „Access is blocked by the organization" (Cross-Tenant-Zugriff). | Konto des richtigen Tenants wählen; Fenster in den Vordergrund holen. |
| Fehlender Scope | Atruvia hat die Einwilligung nicht für alle Scopes erteilt. | Meldung nennt Tenant, Konto und Scope; Atruvia ergänzt die Einwilligung. |
| Konto besitzt weder aktive noch aktivierbare Rolle | Das gewählte Konto hat keine der beiden Rollen im Tenant. | Richtiges Konto wählen oder Rolle zuweisen lassen. |
| PIM-Aktivierung abgelehnt (`ExpirationRule`, `MfaRule`, `TicketingRule`) | Die PIM-Richtlinie des Tenants stellt Bedingungen. | Dauer verringern, Begründung oder Ticket angeben, oder die Rolle vorher im Portal aktivieren. |
| Einladungen im Master deaktiviert | `canReceiveInvitations = false`. | Im Master aktivieren, erneut starten. |
| „Restlaufzeit … nur N Minuten" | Token oder Rolle laufen in weniger als 15 Minuten ab. | Neuen Lauf starten. Betrifft es den Master, sind alle offenen Member betroffen. |
| Member in mehreren Gruppen, in keiner Gruppe, oder keine Templates | Konfiguration oder Master unvollständig. | Konfiguration korrigieren; `New-GovernancePolicyTemplate.ps1 -TenantGroup <Präfix>` ausführen. |
| „… liegt bereits ein offener Request vor" | Ein früherer Lauf hat einen Request angelegt, der nicht angenommen wurde. | Request im Member annehmen, ablehnen oder ablaufen lassen, erneut starten. |
| Schutzschalter (Circuit Breaker) geöffnet | Mehrere HTTP-Fehler hintereinander in diesem Tenant. | Ursache der vorherigen Fehler beheben, Member neu starten. |

## Grenzen

- **Terminierung ist nicht umgesetzt.** Verwaiste (Orphan) und leere (Empty) Beziehungen werden nur gemeldet. Eine Beziehung kann nicht gelöscht werden: Der Master kann das Beenden nur anfordern, der Member beendet direkt. Das Beenden löscht, was bei der Erstellung der Beziehung bereitgestellt wurde, und ist nicht umkehrbar. Es folgt in einem eigenen Schritt (Rolle: Tenant Governance Relationship Administrator, sonst Global Administrator; Scope `TenantGovernance-Relationship.ReadWrite.All` im Member).
- Ein vorhandener offener Request (PendingRequest) wird weder ersetzt noch angenommen; sein Member ist Failed.
- Das Anlegen der Requests bricht beim ersten Fehler ab. Bereits angelegte Requests werden noch angenommen und geprüft.
- Eine Beziehung kann sich auf mehrere Templates mit derselben Rolle stützen. Wird die Rolle aus einem Template entfernt, bleibt der Zugriff bestehen, solange eine andere Beziehung ihn trägt.
- Jede Anmeldung ist interaktiv. Ist der Administrator eines Members eine andere Person, muss sie die Anmeldung durchführen.
- Nur mit `-ConfigurationPath` läuft Phase 2.
- Es wird nichts auf die Festplatte geschrieben, außer der optionalen Logdatei.

## Getestet und nicht getestet

**Live getestet** (Lab: ein Master, ein Member, Gruppe Bank):

- **Vollständiger Lauf von null** (zweimal): Member ohne Beziehung (Modus onboarding), beide Rollen nur berechtigt, daher 4 Anmeldungen. Einladung gesendet und im Master bestätigt, Template erkannt (Missing), Request angelegt, im selben Member-Fenster angenommen, Beziehung aktiv mit erwarteter `policyId` und Version, Ergebnis Ready, Created 1. Einmal mit neu angelegter, einmal mit wiederverwendeter Einladung.
- Läufe mit bereits aktiven Rollen: 1 Anmeldung je Tenant.
- Wiederholung: Current, kein neuer Request.
- Verhalten von Microsoft (manuell im Portal und in Graph): mehrere Requests je Einladung, eine Beziehung je Template, Update in place mit gleicher Beziehungs-ID, Template löschen ändert die Beziehung nicht, `policySnapshot.version` ist vorhanden.
- Abbruch der Anmeldung und Anmeldung mit einem gesperrten Konto stoppen sauber vor dem ersten Graph-Aufruf.

**Offline getestet** (Pester mit simulierten Tenants): alle Klassen des Abgleichs, Rollenwahl für Master und Member, zweite Anmeldung, falsches Konto, falscher Tenant, fehlende Scopes, `-WhatIf`, Fehler bei einem Member ohne Abbruch des Stapels, keine Tokens in Ausgabe, Log und Ergebnis. Die Form der Graph-Antworten ist dabei nachgebildet.

**Nicht getestet:**

- Stale (Erneuerung einer bestehenden Beziehung nach einer Template-Änderung) im Skript.
- Mehrere Templates und mehrere Member in einem Lauf.
- Die Gruppen Inhouse (`Atr`) und Resource (`Rss`).
- PendingRequest, Orphan und Empty im echten Tenant.
- Rückfall auf Global Administrator, Rollen aus einer Gruppenzuweisung (`GOV-PIE-*`), PIM-Richtlinien mit Genehmigung oder Ticket.
- Conditional Access mit der Anmeldung über die Engine, Rolle ohne Enddatum, Tokenlaufzeit über 90 Minuten.
- Ob `-Confirm:$false` und die Rückfrage in jeder Konsole wie erwartet arbeiten.
- Terminierung (nicht umgesetzt).

## Offene Entscheidungen

- Beta für das Anlegen der Requests: v1.0 lehnt den Schlüssel live ab. Reihenfolge und Dauer der Abhängigkeit mit Lennart klären.
- Soll ein vorhandener offener Request mit passender Version angenommen werden, statt den Member als Failed zu melden?
- Umgang mit leeren Templates: Die Beziehung bleibt ohne Rollen aktiv. Lennart empfiehlt, verwaiste und leere Beziehungen später zu beenden.
- Soll `RoleAssignmentSchedule.ReadWrite.Directory` im Consent bleiben, oder aktivieren Operatoren die Rolle immer vorher im Portal?
- Standardwert von `-RoleActivationDurationMinutes` (Atruvia: 2 Stunden).
- Schriftliche Bestätigung für die Engine und für die Weiterverwendung des beta-Endpunkts.
