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
- [Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)
- [Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)
- [Konsolenausgabe](#konsolenausgabe)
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
| Das Löschen eines Templates ändert die Beziehung nicht. | Eine Beziehung ohne Template ist verwaist (Orphan) und muss aktiv beendet werden. Das Skript bietet das Beenden an ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)). |

## Voraussetzungen

- **PowerShell 7.6 oder neuer in `pwsh`, nicht in `powershell.exe`.** Windows PowerShell 5.1 lehnt das Skript sofort mit `ScriptRequiresUnmatchedPSVersion` ab. Version prüfen: `$PSVersionTable.PSVersion`.
- **Ein Arbeitsplatz mit Browser.** Jede Anmeldung öffnet den Systembrowser. Eine unbeaufsichtigte Ausführung gibt es nicht.
- **Das gebaute Modul der AzureApiEngine.** Lennart stellt es bereit; das Skript baut und lädt nichts herunter. Der Ordner muss `AzureApiEngine.psd1`, `AzureApiEngine.dll`, `Microsoft.Identity.Client.dll` und `Microsoft.IdentityModel.Abstractions.dll` enthalten. Standardort: `governanceRelationships\AzureApiEngine` neben dem Skript (anderer Ort: `-EngineModulePath`). Der Ordner gehört nicht ins Repository. Heruntergeladene Dateien einmal freigeben: `Get-ChildItem .\governanceRelationships\AzureApiEngine -Recurse -File | Unblock-File`
- **Administratoreinwilligung.** Atruvia erteilt sie je Tenant vorab für die Anwendung *Microsoft Graph Command Line Tools* (siehe [Scopes](#berechtigungen-und-api-versionen)). Das Skript fordert sie nicht an und erteilt sie nicht. Fehlt ein Scope, stoppt es mit Tenant, Konto und Scope.
- **Rollen.** Je Tenant ein Konto mit **Tenant Governance Administrator** oder **Global Administrator**, aktiv oder in PIM berechtigt (eligible). Das Skript wählt die Rolle selbst (siehe [Anmeldungen und Rollen](#anmeldungen-und-rollen)). Es gibt keinen Rollen-Parameter. Eine bald ablaufende, per PIM aktivierte Rolle erneuert das Skript nur mit `-RenewExpiringRole`; eine direkt zugewiesene aktive Rolle nie. Im Member kann ein **Master-Konto** die Rolle stattdessen über eine Delegation tragen (siehe [Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)); dann gibt es nichts zu aktivieren.
- **Rolle zum Beenden.** Beenden braucht in jedem Member die Rolle **Tenant Governance Relationship Administrator**, ersatzweise **Global Administrator**; **Tenant Governance Administrator genügt nicht** (Lennart: keine Alternative). Dazu der optionale Scope `TenantGovernance-Relationship.ReadWrite.All` im Member. Beides braucht nur, wer ein Beenden bestätigt ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).
- **Aktivierungsdauer.** Das Skript liest die PIM-Richtlinie einer Rolle nie. Ohne `-RoleActivationDurationMinutes` sendet es keine Dauer, und der Tenant legt sie fest (siehe [Anmeldungen und Rollen](#anmeldungen-und-rollen)).
- **Einladungen im Master.** `canReceiveInvitations` muss `true` sein (Standard: aus). Das Skript liest die Einstellung und ändert sie nicht. Nötig für Member im Modus onboarding.
- **Templates im Master.** Je Tenant-Gruppe mindestens ein Template `<Präfix>-Tier<n>-<nn>`. Sie entstehen mit `New-GovernancePolicyTemplate.ps1 -TenantGroup <Präfix>` (siehe [governanceTemplates](../governanceTemplates/README.md)). Ohne Template ist der Member Failed. Eine Ausnahme: Hat ein Member aktive Beziehungen und bestätigt der Operator das Beenden verwaister Beziehungen, läuft er trotzdem; sind alle Beendigungen erfolgreich, ist er Ready (mit einer WARNING, dass die Gruppe keine Templates hat).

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

Lauf (vor jeder Annahme eines Requests fragt das Skript nach; für jede verwaiste oder leere Beziehung fragt es zusätzlich, ob sie beendet wird, Vorgabe Nein):

```powershell
$results = .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
$results | Format-Table Member, Status, Mode, RoleUsed, Created, Renewed, Current, Pending, Orphans, Empty, Terminated, TerminationFailed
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

Erwartete Ausgabe bei einem neuen Member (gekürzt; Einzelheiten und Farben siehe [Konsolenausgabe](#konsolenausgabe)):

```text
╔══ VORBEREITUNG ═══════════════════════════════════════════
  ● Governance-Handshake: Master <master>, 1 Member.
  ✔ AzureApiEngine gestartet (eine Engine für alle Tenants; Tokens nur im Arbeitsspeicher).

╔══ PHASE 1 · MASTER ═══════════════════════════════════════
  ? Anmeldung am Master <master>: Bitte das Konto des Master-Tenants wählen. Das Anmeldefenster kann hinter anderen Fenstern liegen.
  ✔ Angemeldet <konto> · Tenant geprüft · 8 Scopes
  ✔ Rolle 'Tenant Governance Administrator' (bereits aktiv): Restlaufzeit 59 min (begrenzt durch: Token)
  ● <member>: Tenant-ID <id>, Modus onboarding.

╔══ PHASE 2 · TEMPLATES ════════════════════════════════════
  ● Template-Plan <member> · Gruppe tenantGroupBank · Präfix Bnk · 1 verwaltet
      Bnk-Tier1-01  v1  1 Zuweisung

╔══ MEMBER 1 von 1 · <member> (onboarding) ═════════════════
    ? Anmeldung am Member <member>: Bitte ein Konto des Members oder ein Master-Konto (Delegation, GDAP) wählen. ...
    ✔ Angemeldet <konto> · Tenant geprüft · 5 Scopes
    ✔ Rolle 'Tenant Governance Administrator' (bereits aktiv): Restlaufzeit 59 min (begrenzt durch: Token)
    → <member>: Sende die Governance-Einladung an den Master <master>.
    ✔ <member>: Einladung <id> im Master bestätigt (gültig bis ..., wiederverwendet: False).
    ╔═ ABGLEICH ════════════════════════════════════════════
    ● Abgleich für <member>: Missing 1, Stale 0, Current 0, PendingRequest 0, Orphan 0, Empty 0, OtherGroup 0.
    ╔═ REQUESTS ════════════════════════════════════════════
      → Template 1 von 1 · <member>: Lege den Request für das Template 'Bnk-Tier1-01' (Version 1, Missing) an.
      ✔ <member>: Request <id> für 'Bnk-Tier1-01' angelegt (API v1.0).
    ╔═ ANNAHME ═════════════════════════════════════════════
      ┌─ Annahme · Template 1 von 1 ────────────────────────
      │ Template Bnk-Tier1-01 · Version 1
      │ Rolle    Global Administrator · Gruppe GDAP-Bnk-GlobalAdministrator
      │ Wirkung  Die Annahme gewährt dem Master diese Rollen im Member-Tenant <member>.
      └─────────────────────────────────────────────────────
      <Rückfrage des Hosts: Möchten Sie diese Aktion wirklich ausführen? ...>
      ✔ <member>: Request <id> für 'Bnk-Tier1-01' angenommen.
    ╔═ PRÜFUNG ═════════════════════════════════════════════
      ✔ Template 1 von 1 · <member>: Beziehung zum Template 'Bnk-Tier1-01' ist aktiv (Version 1, Missing).

╔══ ZUSAMMENFASSUNG ════════════════════════════════════════
  ● Phase 1 und 2 abgeschlossen: 1 Ready.
  Member   Status  Created Renewed Current Orphans Terminated Dauer
  ──────── ─────── ─────── ─────── ─────── ─────── ────────── ────────
  <member> Ready         1       0       0       0          0 00:00:54
  ● Anmeldungen: 2 (Master 1, Member 1)

Member   Status  InvitationId  Duration
------   ------  ------------  --------
<member> Ready   <id>          00:00:54
```

Die Tabelle am Ende ist die Standardansicht der Ergebnisobjekte, die das Skript unverändert liefert.

## Parameter

| Parameter | Pflicht | Bedeutung |
| --- | --- | --- |
| `-GoverningTenantFqdn` | ja | Master (FQDN oder Tenant-GUID). |
| `-GovernedTenantFqdn` | ja, ohne `-ConfigurationPath` | Ein oder mehrere Member. Zusammen mit `-ConfigurationPath` wählt er Member aus der Konfiguration aus; sie müssen dort stehen. |
| `-ConfigurationPath` | nein | Konfigurationsdatei des Masters (siehe [Konfigurationsdatei](#konfigurationsdatei)). **Ohne sie läuft nur Phase 1**, weil die Tenant-Gruppe eines Members nicht bestimmbar ist. |
| `-EngineModulePath` | nein | Ordner oder `.psd1` der AzureApiEngine. Standard: `governanceRelationships\AzureApiEngine` neben dem Skript. |
| `-RoleActivationDurationMinutes` | nein | Optionale Vorgabe für die Dauer einer **vom Skript** ausgelösten PIM-Aktivierung oder Erneuerung, 1 bis 1440 Minuten. **Kein Standardwert.** Ohne Angabe sendet `selfActivate` keine eigene Dauer (kein `scheduleInfo`); der Tenant legt sie fest, und das Ende der entstehenden aktiven Zuweisung ergibt die Restlaufzeit. Verlangt der Tenant eine Dauer (HTTP 400 wegen der Dauer), stoppt er mit `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben`; das Skript rät keinen Wert. Mit Angabe sendet das Skript genau diese Dauer. Lehnt der Tenant sie mit `ExpirationRule` ab, nennt die Fehlermeldung seine Antwort, und der Tenant ist Failed. Das Skript liest die PIM-Richtlinie nie. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben; eine Vorgabe von höchstens 15 Minuten stoppt den Tenant, bevor etwas aktiviert oder deaktiviert wird. Ohne Wirkung, wenn die Rolle schon aktiv ist und genügend Zeit hat. |
| `-RoleActivationJustification` | nein | Begründung für die PIM-Aktivierung, nur nötig bei aktivierter Justification-Regel. |
| `-RoleActivationTicketNumber`, `-RoleActivationTicketSystem` | nein | Ticketangaben, nur nötig bei aktivierter Ticketing-Regel. |
| `-RenewExpiringRole` | nein | Schalter, Standard: aus. Erlaubt dem Skript, eine aktive, per PIM aktivierte Rolle mit weniger als 15 Minuten Restlaufzeit selbst zu erneuern (`selfDeactivate`, warten, `selfActivate`). **Ohne den Schalter deaktiviert das Skript nie eine Rolle:** Es stoppt mit dem Hinweis, die Rolle im Entra Admin Center zu deaktivieren und das Skript erneut zu starten. Die Neuaktivierung nutzt `-RoleActivationDurationMinutes`, falls angegeben; verlangt der Tenant ohne Angabe eine Dauer, scheitert sie erst nach dem Deaktivieren, deshalb die Dauer besser mitgeben. Ohne Wirkung, wenn die Rolle nicht oder noch lange aktiv ist. |
| `-TimeoutMinutes` | nein | Standard 10 (1 bis 240). Wartezeit je Wartevorgang, etwa bis die Einladung im Master oder ein Request im Member sichtbar ist. Verlängert keine Token. |
| `-LogPath` | nein | UTF-8-Logdatei, wird fortgeschrieben (UTC). Klartext ohne Farb-, Rahmen- und Symbolzeichen. Enthält Tenants, IDs und Konten, nie Tokens. Das Verzeichnis muss existieren. |
| `-Diagnostic` | nein | Schalter, Standard: aus. Zeigt auf der Konsole auch die Detailzeilen, die sonst nur in der Logdatei stehen (gedämpft; siehe [Konsolenausgabe](#konsolenausgabe)). Ändert weder den Ablauf noch die Logdatei noch die Ergebnisse. |
| `-WhatIf`, `-Confirm` | nein | `-WhatIf`: nur Anmeldungen und lesende Aufrufe; die Fragen zum Beenden werden nur aufgelistet. `-Confirm:$false` unterdrückt die Rückfrage vor jeder Annahme. **Zum Beenden gibt es dann keine Rückfrage, und nichts wird beendet** (eine WARNING nennt die verwaisten Beziehungen): Dort heißt `-Confirm:$false` nie „ja“. |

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
2. Am Master anmelden. Vor dem Browserfenster steht eine hervorgehobene Zeile mit Tenant und Kontoart. Vor dem ersten Graph-Aufruf prüft das Skript Tenant, delegierten Tokentyp und Scopes und gibt `Angemeldet <konto> · Tenant geprüft · <n> Scopes` aus (die Logdatei nennt außerdem `Signed in as <konto> in <tenant-id>`).
3. Rolle wählen und bei Bedarf aktivieren oder (mit `-RenewExpiringRole`) erneuern (siehe unten).
4. Je Member den Modus bestimmen (nur lesend): besteht mindestens eine aktive Beziehung (ohne `addOnTenant`), ist es **reconciliation**, sonst **onboarding**.
5. Im Modus onboarding `canReceiveInvitations` prüfen; ist es aus, endet der Lauf vor dem ersten Member.
6. Mit `-ConfigurationPath`: Gruppe und Präfix je Member bestimmen und die verwalteten Templates aus Graph lesen. Die Konsole zeigt je Member eine Zeile mit Gruppe, Präfix und Zählung und je Template eine Zeile (Name, Version, Zuweisungen); die Logdatei bekommt die ausführliche Tabelle. Ein Member ohne eindeutige Gruppe ist Failed und wird nie angemeldet. Ein Member ohne Template ist es auch, außer er hat aktive Beziehungen (Modus reconciliation): Dann entscheidet die Rückfrage zum Beenden, ob er angemeldet wird (siehe [Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).

**Je Member** (nacheinander, Fehler stoppen den Stapel nicht)

1. **Rückfrage zum Beenden** (nur mit `-ConfigurationPath`, nur lesend, noch vor der Anmeldung am Member): Der Master liest die Beziehungen des Members, sucht verwaiste (Orphan) und leere (Empty) Beziehungen und fragt je Beziehung, ob sie beendet wird. Die Antworten werden gesammelt; ausgeführt wird erst am Ende (Schritt 7).
2. Am Member anmelden, prüfen, Rolle wählen und bei Bedarf aktivieren oder (mit `-RenewExpiringRole`) erneuern. Bei einem Master-Konto (Delegation) wird die Rolle stattdessen aus dem Token übernommen, ohne PIM. Hat der Operator ein Beenden bestätigt, bereitet das Skript hier auch die Rolle zum Beenden vor.
3. Onboarding: eine gültige Einladung wiederverwenden, sonst senden. Der Master bestätigt sie in Graph (Backoff bei Propagation).
4. **Abgleich** je verwaltetem Template:

| Klasse | Bedingung | Aktion |
| --- | --- | --- |
| Missing | keine aktive Beziehung mit dieser `policyId` | Request anlegen |
| Stale | Beziehung vorhanden, Version ungleich Version des Templates (als Zahlen) | neuen Request anlegen |
| Current | gleiche Version | nichts |
| PendingRequest | für das Template liegt schon ein offener Request vor | keinen weiteren anlegen, Member ist Failed |

Gemeldet und, nach einem ausdrücklichen Ja, beendet (nie erneuert):

| Klasse | Bedingung | Ausgabe |
| --- | --- | --- |
| Orphan | aktive Beziehung (`createdType = approvedByAdmin`), deren `policyId` zu keinem Template des Masters passt | WARNING in Konsole und Log, Rückfrage zum Beenden |
| Empty | aktive Beziehung (`createdType = approvedByAdmin`) zu einem verwalteten Template ohne Rollenzuweisungen und Anwendungen | WARNING in Konsole und Log, Rückfrage zum Beenden |

Nur gemeldet, nie bearbeitet:

| Klasse | Bedingung | Ausgabe |
| --- | --- | --- |
| OtherGroup | Beziehung zu einem Template einer anderen Gruppe oder mit nicht verwaltetem Namen | Hinweis ohne Warnung |

Die Beziehung zum Template `default` und Beziehungen mit `createdType = addOnTenant` zählen nie. Ein leeres Template ohne Beziehung wird nicht angefordert.

5. **Requests anlegen (Master).** Ein `POST governanceRequests` je Missing oder Stale Template, nacheinander. Der Schlüssel für das Template ist in v1.0 `tenantGovernancePolicyTemplate@odata.bind`. **Live lehnte v1.0 ihn ab** (`Invalid bind property name`); der einmalige Rückfall auf beta mit `governancePolicyTemplate@odata.bind` funktionierte. Die Logdatei nennt den Rückfall als WARN, mit der Antwort von v1.0; die Konsole zeigt einmal je Lauf die kurze Zeile `Request über beta angelegt` (die Einzelheiten dort nur mit `-Diagnostic`). Lehnt Graph ab, weil für das Template schon eine aktive Beziehung besteht, zählt das Template als Current.
6. **Annehmen (Member).** Das Skript wartet, bis die angelegten Requests im Member sichtbar sind, ordnet sie über die Request-ID und die `policyId` zu, zeigt den Snapshot in einem Rahmen (Template mit Version, je Rollenzuweisung Gruppe und Rolle, Anwendungen, der Hinweis auf die Wirkung) und sendet `PATCH status = accepted`. Es fragt vor **jeder** Annahme nach (`ConfirmImpact High`): Die Annahme gewährt dem Master Rollen im Member-Tenant. Im Menü bedeutet `A` „Ja, alle“ und gilt für alle weiteren Rückfragen des Laufs; bei mehreren Requests deshalb mit `J` einzeln bestätigen. Angenommen werden nur Requests, die dieser Lauf angelegt hat.
7. **Prüfen (Master).** Das Skript liest die Beziehungen mit Backoff, bis zu jedem angenommenen Request eine aktive Beziehung mit erwarteter `policyId` und Version besteht. Erst dann zählt sie als Created (war Missing) oder Renewed (war Stale).
8. **Beenden (Member), zuletzt.** Nur nach einem ausdrücklichen Ja und nur, wenn die Schritte 5 bis 7 ohne Problem endeten: je bestätigter Beziehung `PATCH status = terminated`, danach prüft der Master mit Backoff, dass sie nicht mehr aktiv ist ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).

Der Member ist **Ready**, wenn alles gelang, sonst **Failed**. Vor dem ersten Schreibzugriff müssen beide Tokens noch mindestens 5 Minuten gelten.

Das Skript sendet nur GET sowie POST (Einladung, PIM-Aktivierung, PIM-Deaktivierung nur bei der Erneuerung einer Rolle mit `-RenewExpiringRole`, Request) und PATCH (Annahme eines Requests; Beenden einer Beziehung nur nach einem ausdrücklichen Ja).

## Anmeldungen und Rollen

Das Skript gibt kein Konto vor. Im Browser das Konto des genannten Tenants wählen und die Anmeldung vollständig abschließen (MFA). Am Member ist auch ein Konto des Masters möglich, das dort per Delegation (GDAP) eine Rolle trägt ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)). Das Fenster kann hinter anderen Fenstern liegen. Ein Konto im falschen Tenant stoppt diesen Tenant vor dem ersten Graph-Aufruf. Bei einer zweiten Anmeldung muss dasselbe Konto verwendet werden.

**Rollenwahl, je Tenant in fester Reihenfolge** (Master und Member gleich):

1. Tenant Governance Administrator, bereits aktiv: wird verwendet.
2. Tenant Governance Administrator, eligible: wird aktiviert.
3. Global Administrator, bereits aktiv: wird verwendet, mit WARNING.
4. Global Administrator, eligible: wird aktiviert, mit WARNING.
5. Keine davon: Abbruch mit Konto, Tenant und beiden Rollennamen.

Global Administrator ist nur der Rückfall. Dass er die Schreibaufrufe (Einladung, Annahme) ohne Tenant-Governance-Rolle ausführen darf, ist nicht live belegt.

**Rolle zum Beenden** (nur im Member, nur wenn ein Beenden bestätigt wurde; Master und alle anderen Fälle brauchen sie nicht). Beenden braucht in jedem Member die Rolle Tenant Governance Relationship Administrator, ersatzweise Global Administrator; Tenant Governance Administrator genügt nicht; Lennart: keine Alternative. Dieselbe feste Reihenfolge:

1. Tenant Governance Relationship Administrator, bereits aktiv: wird verwendet.
2. Tenant Governance Relationship Administrator, eligible: wird aktiviert.
3. Global Administrator, bereits aktiv: wird verwendet, mit WARNING.
4. Global Administrator, eligible: wird aktiviert, mit WARNING.
5. Keine davon: Es wird nichts beendet (Meldung mit Konto, Tenant und beiden Rollen); alles andere läuft weiter.

Brauchen die Rolle des Members und die Rolle zum Beenden beide eine Aktivierung, aktiviert das Skript beide und meldet danach **genau einmal** ein zweites Mal an: Ein Token trägt beide Rollen. Dient Global Administrator für beide Zwecke, wird er nur einmal aktiviert. Die Rolle zum Beenden wird nie erneuert: Läuft sie in weniger als 15 Minuten ab, entfällt das Beenden mit dem Hinweis, sie im Entra Admin Center zu deaktivieren und das Skript erneut zu starten. Bei einem Master-Konto (Delegation) steht die Rolle zum Beenden im Token; es gibt keine PIM-Abfrage und keine Aktivierung ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).

**Aktivierungsdauer.** Das Skript liest die PIM-Richtlinie einer Rolle nie und hat keine feste Dauer. Ohne `-RoleActivationDurationMinutes` sendet `selfActivate` keine eigene Dauer (kein `scheduleInfo`): Der Tenant legt sie fest, und das Skript rechnet die Restlaufzeit aus dem Ende der entstehenden aktiven Zuweisung (`endDateTime`), wie bei jeder aktiven Rolle. Mit `-RoleActivationDurationMinutes` sendet es genau diese Dauer (`scheduleInfo` mit `expiration` `AfterDuration`). Dass der Tenant einen Request ohne `scheduleInfo` annimmt, ist **nur live zu klären** (siehe [Nicht getestet](#getestet-und-nicht-getestet)).

| Lage | Gesendet | Log und Ergebnis |
| --- | --- | --- |
| keine Angabe, Tenant nimmt an | kein `scheduleInfo` | `Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest ...`, danach `... aktiviert (Status ..., gültig bis ..., vom Tenant festgelegte Dauer: N Minuten)` |
| Angabe, Tenant nimmt an | `scheduleInfo` mit der Dauer | `Aktivierungsdauer: N Minuten (Vorgabe des Operators)` |
| keine Angabe, Tenant verlangt eine Dauer (HTTP 400 wegen der Dauer) | nur dieser eine Request | Stopp: `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben`, mit der Antwort des Tenants. Kein zweiter Versuch, kein geratener Wert. |
| Angabe, Tenant lehnt sie ab (`ExpirationRule`) | nur dieser eine Request | Der Tenant ist Failed; die Meldung nennt die Antwort des Tenants. Kein zweiter Versuch, keine gekürzte Dauer. |

Eine Vorgabe von höchstens 15 Minuten stoppt den Tenant, bevor etwas aktiviert oder deaktiviert wird: Nach der Aktivierung kommt die zweite Anmeldung, und danach müssen noch mindestens 15 Minuten bleiben, die Prüfung der Restlaufzeit bestünde also nie. Bleibt nach der Aktivierung ohne Vorgabe weniger als 15 Minuten (der Tenant hat eine kurze Dauer festgelegt), stoppt der Tenant mit `Restlaufzeit ... nur N Minuten`.

**Rolle läuft bald ab (Erneuerung).** Das Log nennt die Restlaufzeit einer aktiven Rolle (`bereits aktiv, Restlaufzeit N Minuten`); die Konsole zeigt nach jeder Rollenauflösung `Restlaufzeit N min (begrenzt durch: Rolle|Token)`. Sie ergibt sich aus dem spätesten Ende aller aktiven Zuweisungen der Rolle; eine Zuweisung ohne Ende macht die Rolle unbefristet (`Restlaufzeit unbefristet`). Bleiben weniger als 15 Minuten, kann das Skript die Rolle vor dem ersten Governance-Aufruf erneuern, für Master und Member gleich, **aber nur mit `-RenewExpiringRole`**:

1. **Nur eine PIM-Aktivierung wird erneuert.** Die aktiven Zuweisungen der Rolle müssen `assignmentType = Activated` tragen. `Assigned` (direkt als aktiv zugewiesen) oder ein fehlender oder unbekannter Wert stoppt mit einer klaren Meldung, und nichts wird deaktiviert; dann muss ein Administrator die Zuweisung verlängern.
2. **Frühestens 5 Minuten nach dem Beginn der Aktivierung.** PIM erlaubt das Deaktivieren früher nicht. Liegt der Beginn weniger als 5 Minuten zurück, stoppt das Skript, nennt die Wartezeit und deaktiviert nichts.
3. **Nur mit `-RenewExpiringRole`.** Ohne den Schalter (Standard) deaktiviert das Skript nie eine Rolle. Es stoppt mit dem Hinweis, die Rolle im Entra Admin Center (Privileged Identity Management, Meine Rollen, Aktive Zuweisungen) zu deaktivieren und das Skript erneut zu starten; es aktiviert die Rolle dann selbst, ohne eigene Dauer oder mit `-RoleActivationDurationMinutes`. Die Meldung nennt auch `-RenewExpiringRole` als Alternative, und es wurde nichts deaktiviert.
4. **Deaktivieren, warten, neu aktivieren.** `selfDeactivate`, warten, bis die aktive Zuweisung verschwunden ist, dann `selfActivate` ohne eigene Dauer oder mit `-RoleActivationDurationMinutes` (siehe oben), mit der Begründung und den Ticketangaben. Eine Ablehnung durch die Richtlinie des Tenants (ExpirationRule, MfaRule, Genehmigung, Ticket), eine verlangte Dauer oder eine abgelaufene Berechtigung (eligible) zeigt sich erst hier, denn das Skript liest die Richtlinie nicht und prüft die Berechtigung vorher nicht; sie führt zu `Rolle deaktiviert, Neuaktivierung fehlgeschlagen`. Wer eine verlangte Dauer ausschließen will, gibt `-RoleActivationDurationMinutes` mit an. `selfExtend` wird nicht verwendet: Das Verlängern einer aktivierten Rolle braucht einen Administrator.
5. **Zweite Anmeldung.** Sie folgt nach jeder Erneuerung, auch wenn das gehaltene Token die Rolle noch trägt, mit demselben Konto; die Rolle muss im Claim `wids` des neuen Tokens stehen. Das Log nennt `Rolle erneuert: Restlaufzeit vorher N Minuten, aktiviert für M Minuten`; M ergibt sich aus der neuen aktiven Zuweisung.
6. **Scheitert die Neuaktivierung**, nachdem `selfDeactivate` gelang, ist der Tenant Failed (`Rolle deaktiviert, Neuaktivierung fehlgeschlagen`), und die Rolle ist nicht mehr aktiv. Bei einem Member läuft der Stapel mit dem nächsten weiter; beim Master endet der Lauf wie bei jedem Master-Fehler vor dem ersten Member.
7. **Unter `-WhatIf`** nennt das Log nur, was geschehen würde. Der Member ist Planned; ist es der Master, sind alle Member Planned. Fehlt `-RenewExpiringRole`, stoppt auch `-WhatIf` mit dem Hinweis aus Punkt 3, denn der echte Lauf würde ebenso stoppen.

**Anzahl der Anmeldungen je Tenant**

| Ausgangslage | Anmeldungen |
| --- | --- |
| Rolle ist schon aktiv, im Token und hat mindestens 15 Minuten | 1 |
| Rolle ist nur berechtigt (eligible) | 2 |
| Rolle ist aktiv, läuft in weniger als 15 Minuten ab und wird mit `-RenewExpiringRole` erneuert | 2 |
| Master-Konto im Member (Delegation): die Rolle steht schon im Token, nichts wird aktiviert | 1 |
| Ein bestätigtes Beenden über PIM, auch die Rolle zum Beenden ist nur berechtigt (zusammen mit der Rolle des Members): eine zweite Anmeldung für beide | 2 |
| Ein bestätigtes Beenden mit einem Master-Konto (Delegation): die Rolle zum Beenden steht im Token | 1 |

Ein Token enthält nur Rollen, die bei seiner Ausstellung aktiv waren (Claim `wids`). Nach einer Aktivierung durch das Skript fehlt die Rolle im gehaltenen Token. Das Skript meldet dann ein zweites Mal an und prüft, dass `wids` die Rolle enthält. Nach einer Erneuerung stammt das gehaltene Token aus der alten Aktivierung; die zweite Anmeldung liefert ein Token für die neue Laufzeit. Beispiel: Ein Master und ein Member, beide nur berechtigt: 4 Anmeldungen. Wer die Rolle vorher im Entra Admin Center aktiviert, braucht je Tenant eine.

**Laufzeit.** Tokens halten 60 bis 90 Minuten und werden nicht erneuert. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben; maßgeblich ist das frühere Ende von Token und aktiver Rolle. Eine aktivierte Rolle wird am Ende nicht deaktiviert; deaktiviert wird nur bei der Erneuerung mit `-RenewExpiringRole`. Höchstens 20 Member je Lauf; mehr stoppt vor jeder Anmeldung.

## Anmeldung mit einem Master-Konto (GDAP)

Am Member kann sich ein Operator mit einem **Konto des Masters** anmelden (Delegation, GDAP). Ein solches Konto hat im Member **kein Benutzerobjekt**: Es ist weder Mitglied noch Gast des Member-Tenants. Seine Rolle kommt über eine **Gruppe des Masters**, der das Template der Beziehung die Rolle im Member gewährt (`delegatedAdministrationRoleAssignments` im Snapshot der Beziehung). Graph beantwortet `/me` und die PIM-Abfragen für ein solches Konto mit HTTP 400 (`Current authenticated context is not valid for this request ... /me requires a signed-in user`). PIM gibt es für das Konto nicht, und es gibt nichts zu aktivieren.

**Voraussetzungen**

1. **Gruppenmitgliedschaft im Master.** Das Konto ist Mitglied der Master-Gruppe, die im Template die Rolle für den Member erhält (etwa `GDAP-Bnk-PIE-GlobalAdministrator`).
2. **Die Rolle steht im Template.** Das Template der Beziehung gewährt dieser Gruppe `Tenant Governance Administrator` oder `Global Administrator` (`roleTemplates` in `delegatedAdministrationRoleAssignments`). Eine andere Rolle erkennt das Skript nicht.
3. **Angenommene Beziehung.** Master und Member haben eine aktive Beziehung zu diesem Template (Request angenommen). Eine Änderung am Template wirkt im Member erst nach einem angenommenen neuen Request ([Grundregeln](#grundregeln)).
4. **Frisches Token.** Eine Rolle steht nur in Tokens, die nach der Zuweisung ausgestellt wurden (Claim `wids`). Entstand die Mitgliedschaft oder die Beziehung erst vor Kurzem, neu anmelden.

**Was das Skript tut**

1. Nach der Anmeldung und den üblichen Prüfungen (Tenant, delegiertes Token, Scopes) prüft das Skript das Token, **bevor** irgendein Aufruf folgt (`/me`, PIM, `selfActivate`).
2. Stammt das Konto laut Claim `idp` aus dem **Master-Tenant**, und enthält der Claim `wids` die ID von **Tenant Governance Administrator**, wird diese Rolle verwendet. Sonst, enthält `wids` die ID von **Global Administrator**, wird diese verwendet, mit WARNING (feste Reihenfolge wie bei jeder Rolle).
3. Auf diesem Weg über das Token gibt es **kein `/me`, keine PIM-Abfrage, keine Aktivierung, keine zweite Anmeldung und kein Rollenende**. Die Restlaufzeit ist die des Tokens (Claim `exp`); die Regel von mindestens 15 Minuten gilt weiter (`begrenzt durch: Token`). `RoleActivated` ist `false`, `RoleUsed` nennt `<Rolle> (Delegation)`.
4. Danach folgt wie bei jeder Rolle genau ein Lesezugriff auf die Tenant-Governance-API, der HTTP 200 liefern muss. Unter `-WhatIf` läuft derselbe Weg; er enthält nur lesende Aufrufe.

```text
Rolle über Delegation im Token, Restlaufzeit 58 Minuten (begrenzt durch: Token)
```

**Jedes andere Konto** nimmt unverändert den Weg über PIM (Rolle wählen, aktivieren oder erneuern, zweite Anmeldung), auch wenn seine Rolle schon im Token steht; dann zählt auch das Ende der Rolle. Das gilt für Konten des Tenants wie für Gäste anderer Tenants und Microsoft-Konten. Im Master gilt die Regel für das Token nie. Eine Grenze: Ein **Gast des Masters mit Benutzerobjekt** lässt sich am Token nicht von einem delegierten Administrator unterscheiden. Hat er die Rolle schon im Token, gilt er als Master-Konto, also ohne Rollenende und ohne Erneuerung.

**Woher kennt das Skript die Rollen-IDs?** Aus den Abfragen, die die Master-Sitzung ohnehin ausführt, per Anzeigename; fest hinterlegte IDs gibt es nicht. Die Tabelle wird zu Beginn jedes Laufs geleert. Quellen: die PIM-Zuweisungen des Master-Kontos (aktiv und, soweit gelesen, berechtigt), die Snapshots der Beziehungen der Member und die Policy Templates (`roleTemplates` mit Name und ID). Das Skript erkennt eine Rolle also nur, wenn eine dieser Abfragen ihre ID gezeigt hat. Hält das Master-Konto Global Administrator nicht selbst, stammt dessen ID aus dem Snapshot der Beziehung oder, mit `-ConfigurationPath`, aus dem Template.

**Erkennt das Skript das Konto nicht am Token** (kein Claim `idp` des Masters) **oder kennt die Master-Sitzung die ID der Rolle nicht**, beginnt die PIM-Abfrage wie üblich, und `/me` ist der erste Aufruf. Lehnt Graph ihn mit HTTP 400 ab (`Current authenticated context is not valid` oder `requires a signed-in user`), gilt die Rolle aus `wids`, falls sie dort steht; das kostet genau einen abgelehnten Aufruf mehr, danach folgt der Lesezugriff. Steht sie nicht dort, stoppt der Member mit der Meldung aus der Tabelle unten.

**Global Administrator.** Er ist nur der Rückfall: Das Log warnt (`Rückfall auf 'Global Administrator' ...`), weil die Rolle weitreichender ist als für den Handshake nötig. Dass ein delegierter Global Administrator die Tenant-Governance-Aufrufe ausführen darf, ist nicht belegt (siehe unten).

| Meldung | Bedeutung | Maßnahme |
| --- | --- | --- |
| `Rolle über Delegation im Token, Restlaufzeit N Minuten (begrenzt durch: Token)` (Logdatei; die Konsole zeigt `Rolle '<Rolle>' (Delegation): Restlaufzeit N min (begrenzt durch: Token)`) | Die Rolle kommt aus `wids`; das Token trägt noch N Minuten. | Keine. |
| `Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. Gruppenmitgliedschaft im Master und die Rolle im Template prüfen.` | Graph lehnt die PIM-Abfrage ab (kein Benutzerobjekt), und `wids` enthält keine der beiden Rollen, deren ID die Master-Sitzung kennt. Der Member ist Failed; die übrigen laufen weiter. Das Log nennt die Rollen-IDs im Token und die IDs, die die Master-Sitzung ermittelt hat. | Mitgliedschaft in der Master-Gruppe, die Rolle im Template und die angenommene Beziehung prüfen, dann neu anmelden. Steht im Log `nicht aus der Master-Sitzung ermittelt` bei der erwarteten Rolle, hat keine Abfrage des Masters ihre ID gezeigt: Dann muss das Template der Beziehung die Rolle nennen, und der Lauf braucht eine bestehende Beziehung des Members (Snapshot) oder `-ConfigurationPath` (Template). |
| `Der Governance-Lesezugriff ... mit der Rolle '...' aus dem Token (Delegation) fehlgeschlagen` | Die Tenant-Governance-API lehnt die Rolle aus dem Token ab. | Meldung und Rolle prüfen; bei Global Administrator ist offen, ob die API ihn zulässt. |
| `Restlaufzeit ... nur N Minuten ... Rolle über Delegation im Token (ohne eigenes Ende)` | Das Token endet in unter 15 Minuten; das Skript kennt kein Rollenende. | Neu anmelden (neuer Lauf). |

**Nicht getestet** (nur live zu klären; offline getestet ist das Verhalten des Skripts gegen nachgebildete Antworten):

- **Inhalt von `wids` eines delegierten Tokens.** Ob das Token die Rolle der Master-Gruppe als Rollen-ID enthält und ob diese ID der ID aus Snapshot, Template und PIM-Abfrage entspricht.
- **Der Claim `idp`.** Die Erkennung als Master-Konto setzt `idp` mit der Tenant-ID des Masters voraus. Fehlt er, greift der Weg über die HTTP-400-Antwort (ein zusätzlicher, abgelehnter Aufruf). Auch der Wortlaut dieser Antwort ist nur aus einem Lauf bekannt.
- **Tenant-Governance-Lesezugriff, Einladung und Annahme (`PATCH`) mit einem delegierten Global Administrator.** Das Skript führt sie wie mit jeder Rolle aus; ob die API sie für diese Rolle zulässt, ist offen.
- Eine Delegation, die inzwischen beendet wurde: Das gehaltene Token trägt die Rolle bis zu seinem Ablauf, und das Skript prüft sie nicht erneut.

## Beenden verwaister und leerer Beziehungen

Ein Lauf macht alles: **suchen, nachfragen, Requests anlegen, annehmen, prüfen und zuletzt beenden.** Das Skript beendet nie ohne ein ausdrückliches Ja des Operators. Die Funktion setzt `-ConfigurationPath` voraus, weil nur dann die Templates des Masters bekannt sind. Das Beenden löscht, was bei der Erstellung der Beziehung bereitgestellt wurde, und ist nicht umkehrbar.

**Voraussetzung.** Beenden braucht in jedem Member die Rolle **Tenant Governance Relationship Administrator**, ersatzweise **Global Administrator**; **Tenant Governance Administrator genügt nicht**; Lennart: keine Alternative. Dazu der optionale Scope `TenantGovernance-Relationship.ReadWrite.All` im Member. Fehlt er, schlägt die Anmeldung nicht fehl; erst ein bestätigtes Beenden stoppt mit einer Meldung (Tenant, Konto, Scope), und das Skript fordert die Einwilligung nicht an.

**Was angeboten wird.** Nur aktive Beziehungen mit `createdType = approvedByAdmin`:

| Klasse | Bedingung |
| --- | --- |
| Orphan | Die `policyId` passt zu **keinem** Template des Masters (in keiner Gruppe). |
| Empty | Das verwaltete Template der Beziehung hat weder Rollenzuweisungen noch Anwendungen. |

Nie angeboten werden OtherGroup (Template einer anderen Gruppe), das Template `default`, `addOnTenant`, Beziehungen anderer `createdType` oder Status und Beziehungen ohne lesbare `policyId`. Die Prüfung läuft auch, wenn die Gruppe keine verwalteten Templates hat. Hat der Master keine Template-Liste geliefert (Lesefehler, oder kein einziges Template, auch nicht `default`), wird **nichts** angeboten: Eine leere Liste nach einem Fehler darf nie jede Beziehung zu einer verwaisten machen. Bei einem Lesefehler endet der Lauf ohnehin vor dem ersten Member.

**Rückfrage** (je Beziehung, wenn die verwaisten Beziehungen gemeldet werden: **vor der Anmeldung am Member und vor jedem Request**; Vorgabe **Nein**):

```text
Snapshot der Beziehung: policyId '<policyId>', Version <n>, Rollen: <Rollennamen des Snapshots>.
Es wurde festgestellt, dass die Beziehung (ID: <id>) mit dem Tenant <FQDN> (Tenant-ID: <tenantId>) kein zugehöriges Template hat. Möchten Sie sie beenden?
```

Bei Empty lautet der Schluss `... ein leeres Template (<Name>) hat. Möchten Sie sie beenden?`. Bliebe im Member danach **keine aktive Beziehung außer `default`** (schon bestätigte Beendigungen zählen mit; neue Beziehungen, die dieser Lauf anlegt, auch), steht eine zusätzliche Zeile `Achtung: Danach besteht im Member keine aktive Beziehung mehr außer 'default'.` unter dem Snapshot. Die Antworten werden jetzt gesammelt und erst am Ende ausgeführt.

| Lage | Verhalten |
| --- | --- |
| Gewöhnlicher Lauf in einer interaktiven Sitzung | Rückfrage je Beziehung. |
| `-WhatIf` | Nur Auflistung der Fragen (`WhatIf: ... Rückfrage: ...`); nichts wird gefragt, gesendet oder beendet. |
| `-Confirm:$false` oder nicht interaktive Sitzung | Keine Rückfrage, **nichts wird beendet**, eine WARNING nennt die gefundenen Beziehungen. `-Confirm:$false` heißt hier nie „ja“. |
| Antwort `N`, Eingabetaste, ein Fehler beim Fragen | Nein; die Beziehung bleibt unverändert. |

**Ausführung** (zuletzt, im selben Member-Fenster, eine Beziehung nach der anderen, und nur wenn Anlegen, Annahme und Prüfung der Requests ohne Problem endeten; sonst bliebe der Member womöglich ohne die neuen und ohne die alten Beziehungen):

1. Voraussetzungen: Scope, Rolle zum Beenden und beide Tokens noch mindestens 5 Minuten. Fehlt etwas, wird keine Beziehung beendet; die Meldung nennt Tenant, Konto und das Fehlende.
2. Die Templates der Gruppe und die Beziehungen des Members **noch einmal** im Master lesen (nur lesend) und die Auswahl der Rückfrage wiederholen. Die Templates liest der Lauf sonst nur einmal; zwischen Rückfrage und Beenden liegen Anmeldung, Rollenvorbereitung und Phase 2. Ist eine bestätigte Beziehung nicht mehr derselbe Fall (etwa weil der Master ein leeres Template inzwischen mit Rollen gefüllt hat, oder weil es zur `policyId` jetzt ein Template gibt), wird sie nicht beendet; ein Ja gilt nur für den Fall, nach dem gefragt wurde. Lässt sich der Master nicht erneut lesen, wird nichts beendet. Eine Beziehung, die nicht mehr aktiv ist, geht zum nächsten Schritt weiter und wird dort nicht angefasst.
3. Die Beziehungen des Members frisch im Master lesen (mit den in diesem Lauf angelegten). Eine Beziehung, die nicht mehr aktiv ist, wird nicht angefasst; hat sie sich seit der Rückfrage geändert (`createdType`, `policyId`), wird sie nicht beendet.
4. `PATCH /directory/tenantGovernance/governanceRelationships/{id}` (v1.0) mit `{ "status": "terminated" }` über `Invoke-Graph`, im Member. **Kein Rückfall auf beta.** Lehnt Graph ab, stehen HTTP-Status, `error.code` und `error.message` im Log, und diese Beendigung gilt als fehlgeschlagen; die übrigen werden weiter versucht (außer nach einem Fehler ohne HTTP-Antwort, etwa einem offenen Schutzschalter).
5. Der Master liest die Beziehungen mit Backoff (Zeitlimit `-TimeoutMinutes`), bis die Beziehung nicht mehr `active` ist.

Das Log nennt jede Entscheidung und jeden Aufruf mit Beziehungs-ID, `policyId` und Template (bei Orphan `(keines)`), nie Tokens. Auch wenn für alle bestätigten Beziehungen zugleich nichts beendet wird (Voraussetzung fehlt, Phase 2 mit Problemen, Master nicht lesbar), steht je Beziehung eine WARNING mit diesen Angaben im Log; der Grund steht in der Meldung davor.

**Rolle zum Beenden.** Sie wird je Member nur vorbereitet, wenn mindestens ein Beenden bestätigt wurde.

- **Hauptweg: Master-Konto per Delegation (GDAP).** Das Konto trägt die Rolle im Claim `wids`, weil das Template der Beziehung sie der Master-Gruppe gewährt. Der bestehende Weg ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)) bleibt unverändert; zusätzlich liest das Skript aus `wids`: ist Relationship Administrator enthalten, gilt er; sonst Global Administrator mit WARNING; sonst wird nichts beendet, und die Meldung nennt Konto, Tenant und beide Rollen (das Log nennt die Rollen-IDs im Token). Es gibt keine PIM-Abfrage, keine Aktivierung und keine zweite Anmeldung. Die Rollen-IDs stammen per Anzeigename aus den Abfragen der Master-Sitzung (Snapshots, Templates, PIM-Zuweisungen); fest hinterlegte IDs gibt es nicht. **Damit der Hauptweg gelingt, muss das Template der Beziehung die Rolle `Tenant Governance Relationship Administrator` (`roleTemplates`) der Master-Gruppe gewähren, in der das Konto Mitglied ist.**
- **Member-Konto mit Benutzerobjekt (PIM).** Dieselbe feste Reihenfolge wie sonst (siehe [Anmeldungen und Rollen](#anmeldungen-und-rollen)). Brauchen die Rolle des Members und die Rolle zum Beenden beide eine Aktivierung, aktiviert das Skript beide und meldet danach genau **einmal** ein zweites Mal an: ein Token mit beiden Rollen. Wird `Global Administrator` als Rückfall zum Beenden verwendet, steht dazu eine WARNING im Log, auch wenn dieselbe Rolle schon die Rolle des Members ist und nur einmal aktiviert wird. Trägt das gehaltene Token die Rolle des Members schon und braucht **nur** die Rolle zum Beenden ein neues Token, und scheitert dann die zweite Anmeldung (Browser geschlossen, falsches Konto, kein Token), bleibt das gehaltene Token in Gebrauch: Der Member läuft mit Phase 2 weiter, nur das Beenden entfällt (Meldung: `Die zweite Anmeldung für die Rolle zum Beenden '...' ist gescheitert; das gehaltene Token bleibt in Gebrauch.`), der Member endet **Failed** mit den Beziehungs-IDs, und `RoleActivated` zeigt die Aktivierung in PIM. Fehlt dagegen auch die Rolle des Members im gehaltenen Token, stoppt der Tenant wie bisher.

**Schutz vor Selbstaussperrung** (Weg über Delegation: Die Rolle kommt aus einer Beziehung). Vor jedem Beenden prüft das Skript an den Snapshots der **verbleibenden aktiven Beziehungen** (auch der in diesem Lauf angelegten oder erneuerten), ob sie jede Rolle des Kontos noch gewähren: die Rolle des Members und die Rolle zum Beenden. Täte das keine, wird diese Beziehung **nicht** beendet, und die Meldung nennt den Grund. Beziehungen, die eine solche Rolle gewähren, kommen zuletzt; die letzte davon bleibt, wenn keine andere Beziehung die Rolle gewährt. Ob das Konto Mitglied der Gruppe ist, die die Rolle erhält, sieht das Skript nicht: Der Schutz rechnet nur mit den Snapshots. Für das Konto aus PIM gibt es keinen solchen Schutz, denn seine Rolle kommt nicht aus einer Beziehung.

**Ergebnis.** `Terminated` zählt die beendeten Beziehungen (im Master nicht mehr aktiv), `TerminationFailed` die bestätigten, aber nicht beendeten (PATCH abgelehnt, Prüfung abgelaufen, Scope, Rolle oder Schutz vor Selbstaussperrung fehlt, oder Phase 2 hatte Probleme). Ein gescheitertes Beenden macht den Member **Failed**; die Beziehungs-IDs und die Gründe stehen in `Message`. Angelegte und angenommene Requests bleiben. Hat die Tenant-Gruppe keine Templates und gelang jedes bestätigte Beenden, ist der Member **Ready**, mit einer WARNING, dass die Gruppe keine Templates hat. Ohne bestätigtes Beenden bleibt ein solcher Member Failed (ohne Anmeldung, mit der bisherigen Meldung). `RoleUsed` nennt dann auch die Rolle zum Beenden: `<Rolle>; Beenden: <Rolle>`.

| Meldung (Auszug) | Bedeutung | Maßnahme |
| --- | --- | --- |
| `Voraussetzung nicht erfüllt: ... fehlt dem Token des Kontos ... die vorab bereitzustellende Berechtigung TenantGovernance-Relationship.ReadWrite.All` | Der optionale Scope fehlt. Es wurde nichts beendet; Phase 2 lief. | Atruvia ergänzt die Einwilligung; neuer Lauf. |
| `Beziehungen werden in '<tenant>' ... nicht beendet: Das Token des Kontos ... enthält weder 'Tenant Governance Relationship Administrator' noch 'Global Administrator' (Claim wids)` | Delegation: keine der beiden Rollen im Token. | Das Template der Beziehung muss die Rolle der Master-Gruppe gewähren; Mitgliedschaft prüfen, neu anmelden. |
| `... besitzt dort weder eine aktive noch eine in PIM aktivierbare Zuweisung für 'Tenant Governance Relationship Administrator' oder 'Global Administrator'` | PIM-Weg: keine der beiden Rollen. | Rolle zuweisen oder als berechtigt vergeben. |
| `Selbstaussperrung: Nach dem Beenden gewährt keine verbleibende aktive Beziehung (Snapshot) mehr die Rolle ...` | Der Schutz verhinderte das Beenden. | Erst eine andere Beziehung herstellen, die die Rolle gewährt, oder bewusst im Portal beenden. |
| `PATCH abgelehnt: HTTP ..., error.code='...', error.message='...'` | Graph lehnte `status = terminated` ab. Kein Rückfall auf beta. | Meldung prüfen (Rolle, Scope, Zustand der Beziehung). |
| `PATCH gesendet, aber die Beziehung ist nach N Sekunden im Master noch aktiv (Propagation-Timeout)` | Der Master zeigt den neuen Status noch nicht. | Im Master prüfen (`GET governanceRelationships`), notfalls `-TimeoutMinutes` erhöhen. |
| `Phase 2 meldet Probleme beim Anlegen, bei der Annahme oder bei der Prüfung der Requests; es wird nichts beendet.` | Beendet wird nur nach einem fehlerfreien Phase 2. | Probleme beheben, Lauf wiederholen. |
| `Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall 'Empty' (oder 'Orphan') mehr ...` | Der Master hat ein Template oder die Beziehung seit der Rückfrage geändert. Es wurde nichts beendet; Phase 2 lief. | Neuer Lauf; das Skript fragt dann nach dem jetzigen Fall. |
| `Die Templates und Beziehungen konnten vor dem Beenden im Master nicht erneut gelesen werden: ...` | Lesefehler im Master vor dem Beenden. Es wurde nichts beendet. | Ursache beheben, Lauf wiederholen. |
| `Die zweite Anmeldung für die Rolle zum Beenden '...' ist gescheitert; das gehaltene Token bleibt in Gebrauch.` | Nur die Rolle zum Beenden brauchte ein neues Token. Phase 2 lief, es wurde nichts beendet; die Rolle bleibt in PIM aktiv. | Lauf wiederholen und die zweite Anmeldung mit demselben Konto abschließen. |

**Nicht getestet** (nur live zu klären; offline getestet ist das Verhalten des Skripts gegen nachgebildete Antworten):

- **Body und Statuscode** von `PATCH ... { "status": "terminated" }` und ob v1.0 das Beenden durch den Member so annimmt. Die Dokumentation zu `Update governanceRelationship` (v1.0) nennt genau diesen Body und als Antwort `200 OK` mit der aktualisierten Beziehung; das Skript wertet die Antwort nicht aus und prüft den Status im Master. Live ist das nicht bestätigt.
- **Darf ein delegierter Global Administrator `terminated` setzen?** Und ob der Relationship Administrator über Delegation genügt.
- **Genügt Tenant Governance Administrator zum Beenden?** Die Dokumentation zu `Update governanceRelationship` (v1.0) nennt neben dem Relationship Administrator auch ihn als unterstützte Rolle. Die Vorgabe (Lennart) lautet: genügt nicht, keine Alternative; das Skript folgt der Vorgabe. Stammt sie aus einer Ablehnung im Live-Betrieb, ist nichts zu tun; sonst wäre zu prüfen, ob die Rolle des Members zum Beenden ausreicht.
- **Propagationszeit** bis der Master die Beziehung nicht mehr als `active` zeigt, und welcher Status dann steht.
- **Verschwindet die Rolle im Member nach dem Beenden?** Das hängt davon ab, ob die beendete Beziehung sie gewährte; das Skript beendet die Beziehung, die die Rolle trägt, zuletzt und nur, wenn eine andere sie weiter gewährt.
- **Die zusätzliche Rollen-ID** `08372b87-7d02-482a-9e02-fb03ea5fe193` im delegierten Token: Das Skript kennt sie nicht (keine festen IDs). Das Log nennt die Rollen-IDs im Token und die der Master-Sitzung; steht sie dort neben der erwarteten Rolle, ist zu klären, welche Rolle das ist.
- Ob die Liste der Beziehungen die `roleTemplates` im `policySnapshot` liefert (Grundlage des Schutzes vor Selbstaussperrung und der Rollennamen in der Rückfrage).
- Die Rückfrage in jeder Konsole (VS Code, Windows Terminal, ISE) und die Erkennung einer nicht interaktiven Sitzung dort; die Erkennung selbst ist offline mit nachgebildeten Werten der Sitzung geprüft (Benutzeroberfläche, `-NonInteractive`, umgeleitete Eingabe), nicht in den echten Konsolen.

## Konsolenausgabe

Die Ausgabe ist reine Darstellung: Abläufe, Meldungen der Logdatei und Ergebnisobjekte sind dieselben. Nur `Write-Log` schreibt auf die Konsole; jede Zeile läuft durch den Filter, der Bearer- und JWT-Werte entfernt.

**Banner.** Jede Phase beginnt mit einer Zeile `╔══ TITEL ═══`. Innerhalb eines Members stehen leichtere Zeilen `╔═ TITEL ═══`:

| Banner | Inhalt |
| --- | --- |
| `VORBEREITUNG` | Parameter, Konfiguration, Tenant-IDs, Engine |
| `PHASE 1 · MASTER` | Anmeldung und Rolle im Master, Modus der Member |
| `PHASE 2 · TEMPLATES` | Templates der Tenant-Gruppen (nur mit `-ConfigurationPath`) |
| `MEMBER n von N · <FQDN> (<Modus>)` | ein Member |
| `ABGLEICH`, `REQUESTS`, `ANNAHME`, `PRÜFUNG`, `BEENDEN` | die Schritte eines Members (nur wenn der Schritt läuft) |
| `ZUSAMMENFASSUNG` | Status je Member, Zahl der Anmeldungen |

**Symbole.** Jede Zeile trägt ein Symbol und gehört zu einem Level der Logdatei:

| Symbol | ASCII | Bedeutung | Level |
| --- | --- | --- | --- |
| ✔ | `[OK]` | erledigt | INFO |
| ✖ | `[FEHLER]` | Fehler | ERROR |
| ▲ | `[WARN]` | Warnung (gelb) | WARN |
| ● | `[INFO]` | Information | INFO |
| → | `[>]` | Aktion läuft | INFO |
| ? | `[?]` | wartet auf den Operator | INFO |

Eine WARN-Zeile erscheint als Zeile mit ▲, nicht mehr im Warnstrom von PowerShell (`3>` fängt sie nicht ab; dafür gibt es `-LogPath`).

**Ohne Unicode und Farben.** Das Skript wählt den ASCII-Rückfall (Kürzel statt Symbole, `+ = - |` statt der Rahmenzeichen, keine Farben), wenn

- die Ausgabe der Konsole umgeleitet ist (in `pwsh.exe`; der Visual Studio Code Host leitet seine Ausgabe selbst um und zählt nicht),
- die Umgebungsvariable `NO_COLOR` gesetzt und nicht leer ist,
- `TERM` den Wert `dumb` hat,
- der Host nicht `ConsoleHost` oder `Visual Studio Code Host` ist, oder
- unter Linux und macOS die Ausgabekodierung die Zeichen nicht abbildet.

```text
+== MEMBER 1 von 1 · <member> (reconciliation) ==============
    [?]      Anmeldung am Member <member>: ... Das Anmeldefenster kann hinter anderen Fenstern liegen.
    [OK]     Angemeldet <konto> · Tenant geprüft · 5 Scopes
    += ANNAHME =============================================
      +- Annahme · Template 1 von 1 ------------------------
      | Template Bnk-Tier1-01 · Version 5
      | Rolle    Rolle 1 · Gruppe GDAP-PIE-1
      | Wirkung  Die Annahme gewährt dem Master diese Rollen im Member-Tenant <member>.
      +-----------------------------------------------------
```

**Einrückung und Zähler.** Die Einrückung folgt der Ebene: Master 0, Member 1, je Template 2. Zähler stehen im Banner (`Member 2 von 5`) und je Template in den Zeilen (`Template 1 von 3`).

**Hinweis vor der Anmeldung.** Vor jedem Browserfenster steht eine hervorgehobene Zeile (schwarz auf gelb): welcher Tenant, welche Kontoart (Master: Konto des Master-Tenants; Member: Konto des Members oder Master-Konto per Delegation; zweite Anmeldung: dasselbe Konto wie zuvor) und dass das Fenster hinter anderen Fenstern liegen kann. Das Skript gibt weiterhin kein Konto vor.

**Snapshot vor der Annahme.** Ein Rahmen zeigt Template mit Version, je Rollenzuweisung die Rollen und die Gruppe, die Anwendungen und eine Zeile zur Wirkung: Die Annahme gewährt dem Master diese Rollen im Member-Tenant. Den Namen der Gruppe liefert `groupDisplayName` der Rollenzuweisung im Snapshot, sonst `group.displayName`; fehlt er, steht die Gruppen-ID, sonst `(unbekannt)`, nie eine leere Gruppe. Danach folgt die Rückfrage von `ShouldProcess`. Text und Menü der Rückfrage erzeugt der Host (`[J] Ja [A] Ja, alle ...`); das Skript enthält keinen eigenen Rückfragetext und ändert ihn nicht.

**Restlaufzeit.** Nach jeder Rollenauflösung steht `Rolle '<Rolle>' (bereits aktiv|neu aktiviert|erneuert|Delegation): Restlaufzeit N min (begrenzt durch: Rolle|Token)`.

**Zusammenfassung.** Eine Tabelle je Member (`Status`, `Created`, `Renewed`, `Current`, `Orphans`, `Terminated`, `Dauer`; `Failed` rot, `Planned` gelb, `Ready` grün) und die Zeile `Anmeldungen: N (Master a, Member b)`. Danach liefert das Skript dieselben Ergebnisobjekte wie zuvor ([Ergebnis lesen](#ergebnis-lesen)).

**Einzelheiten und `-Diagnostic`.** Wo eine kürzere Zeile eine ausführliche ersetzt, steht die ausführliche nur in der Logdatei, auf der Konsole nur mit `-Diagnostic` (gedämpft grau): die Lesezugriffe (`Governance-Lesezugriff ...: HTTP 200`, der erwartete `HTTP 403` vor der Aktivierung), die Rollen im Token, die Aktivierungsdauer, die Tabelle des Template-Plans, `Signed in as ...` und die lange Zeile zum Rückfall auf beta. Der Rückfall auf beta erscheint auf der Konsole einmal je Lauf als eine kurze Zeile (`Request über beta angelegt`).

**Logdatei.** Klartext in UTF-8, ohne Farb-, Rahmen- und Symbolzeichen. Sie enthält dieselben Zeilen wie zuvor und die neuen. Ein Banner steht als `=== TITEL ===` (Schritt: `--- TITEL ---`), Zähler und Einrückung stehen nur auf der Konsole.

## Ergebnis lesen

| Status | Bedeutung | Nächster Schritt |
| --- | --- | --- |
| Invited | Einladung im Master bestätigt. Nur ohne `-ConfigurationPath`; Phase 2 lief nicht. | Lauf mit `-ConfigurationPath`. |
| Ready | Mit `-ConfigurationPath`: alle verwalteten Templates sind hergestellt oder aktuell. Ohne: eine aktive Beziehung besteht, Anmeldung und Rolle sind bestätigt. | Keiner. |
| Planned | Nur mit `-WhatIf`: hier würde das Skript schreiben. | Lauf ohne `-WhatIf`. |
| Failed | Fehler bei genau diesem Member. Meldung in der Konsole und in `Message`. | Ursache beheben, Member erneut starten. |

Zählwerte je Member: `Created` und `Renewed` (erst nach der Prüfung; sie zählen Beziehungen, nicht Rollen), `Current`, `Pending` (offene Requests), `Orphans`, `Empty`, `Terminated` (beendete Beziehungen) und `TerminationFailed` (bestätigte, aber nicht beendete). `Templates` und `TemplateCount` zeigen die ermittelten Templates. `RoleUsed` und `RoleActivated` nennen die verwendete Rolle und ob das Skript sie aktiviert oder erneuert hat (auch die Rolle zum Beenden). Bei einem Master-Konto, dessen Rolle aus dem Token kommt, steht in `RoleUsed` `<Rolle> (Delegation)` und `RoleActivated` ist `false` ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)).

Ein erneuter Lauf ist gefahrlos, auch nach einem Abbruch: Es bleibt kein lokaler Zustand zurück. Hergestellte Templates sind Current und werden nicht erneut angefordert. Fehlgeschlagene Member lassen sich allein wiederholen: `-GovernedTenantFqdn` nennt nur diese Member.

Die Konsole zeigt am Ende zusätzlich die farbige Zusammenfassung ([Konsolenausgabe](#konsolenausgabe)); sie liest die Ergebnisobjekte nur und ändert sie nicht. Das Skript liefert dieselben Objekte wie zuvor (dieselben Eigenschaften und Werte).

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
| Member, **optional** | `TenantGovernance-Relationship.ReadWrite.All`: nur zum Beenden einer Beziehung. Fehlt der Scope, schlägt die Anmeldung nicht fehl; ein bestätigtes Beenden stoppt dann mit einer Meldung (Tenant, Konto, Scope). |

`RoleAssignmentSchedule.ReadWrite.Directory` beschreibt Entra als Lesen, Aktualisieren und Löschen aktiver Rollenzuweisungen. Das Skript nutzt es nur für die Prüfung der aktiven Rolle, für `selfActivate` und, nur mit `-RenewExpiringRole`, für `selfDeactivate`. Die PIM-Richtlinie einer Rolle liest das Skript nie; dafür gibt es keinen Scope.

| Aufruf | Version | Tenant |
| --- | --- | --- |
| `GET /me` | v1.0 | Master, Member |
| `GET .../roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `GET .../roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `POST /roleManagement/directory/roleAssignmentScheduleRequests` (selfActivate, selfDeactivate nur bei der Erneuerung mit `-RenewExpiringRole`) | v1.0 | Master, Member |
| `GET /directory/tenantGovernance/settings` | v1.0 | Master |
| `GET .../governanceRelationships`, `GET .../governancePolicyTemplates` | v1.0 | Master |
| `GET`, `POST .../governanceInvitations` | v1.0 | Master (GET), Member (GET, POST) |
| `GET .../governanceRequests` | v1.0 | Master, Member |
| `POST .../governanceRequests` | v1.0, Rückfall beta | Master |
| `PATCH .../governanceRequests/{id}` (accepted) | v1.0 | Member |
| `PATCH .../governanceRelationships/{id}` (`{ "status": "terminated" }`, nur nach einem ausdrücklichen Ja) | v1.0, **kein** Rückfall auf beta | Member |

Beta kommt nur beim Anlegen eines Requests vor und war in allen Läufen nötig: v1.0 antwortete jedes Mal mit `400 Invalid bind property name tenantGovernancePolicyTemplate`, der Rückfall auf beta war jedes Mal erfolgreich. Die Verwendung von beta in Produktivumgebungen unterstützt Microsoft nicht. Das Beenden einer Beziehung nutzt ausschließlich v1.0.

Die vier PIM-Aufrufe (`/me`, beide `filterByCurrentUser` und `selfActivate`) entfallen bei einem Master-Konto im Member, wenn das Skript es am Token erkennt und die Rolle aus `wids` übernimmt. Sonst ist `/me` der erste Aufruf, den Graph mit HTTP 400 ablehnt ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)).

**Transport.** Alle Graph-Aufrufe laufen über die AzureApiEngine (eine Funktion, `Invoke-Graph`). Sie hält mehrere Tenant-Tokens im selben Prozess und liefert nach der Rollenaktivierung per zweiter Anmeldung ein Token mit der Rolle. Mit Lennart abgestimmt (Daily 23.11.), die schriftliche Bestätigung steht aus.

Wiederholt werden HTTP 429, `Group <id> does not exist`, HTTP 404 beim Lesen von Einladungen und Requests (Propagation) und einmalig HTTP 403 nach einer Rollenaktivierung (Wartezeit 4, 8, 16, danach 30 Sekunden, höchstens 7 Versuche). **HTTP 502, 503 und 504 werden nicht wiederholt**; `Retry-After` wird nicht ausgewertet.

## Fehlersuche

| Meldung (Auszug) | Ursache | Maßnahme |
| --- | --- | --- |
| `ScriptRequiresUnmatchedPSVersion` | In `powershell.exe` gestartet. | `pwsh` starten. |
| Engine-Modul nicht gefunden oder Datei fehlt | Modulordner fehlt oder ist unvollständig. | Modul von Lennart nach `governanceRelationships\AzureApiEngine` legen oder `-EngineModulePath` angeben. `Unblock-File` ausführen. |
| Modul „bereits geladen" oder Type-Data-Fehler | Zweiter Lauf im selben Terminal nach einem Modulwechsel. | Neues `pwsh` starten. |
| `Sign-in did not complete for <tenant>` | Anmeldung abgebrochen oder Fenster verdeckt; auch bei „Access is blocked by the organization" (Cross-Tenant-Zugriff). | Konto des richtigen Tenants wählen; Fenster in den Vordergrund holen. |
| Fehlender Scope | Atruvia hat die Einwilligung nicht für alle Scopes erteilt. | Meldung nennt Tenant, Konto und Scope; Atruvia ergänzt die Einwilligung. Das Skript fordert sie nicht an. |
| Konto besitzt weder aktive noch aktivierbare Rolle | Das gewählte Konto hat keine der beiden Rollen im Tenant. | Richtiges Konto wählen oder Rolle zuweisen lassen. |
| `Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. ...` | Ein Master-Konto hat im Member kein Benutzerobjekt (PIM-Abfrage mit HTTP 400 abgelehnt) und trägt keine der beiden Rollen im Token. | [Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap): Gruppenmitgliedschaft im Master, Rolle im Template, angenommene Beziehung, neu anmelden. |
| `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben` | `selfActivate` ohne eigene Dauer (ohne `scheduleInfo`) lehnte der Tenant mit HTTP 400 wegen der Dauer ab (etwa `ExpirationRule`). Die Meldung nennt die Antwort des Tenants. Bei einer Erneuerung steht sie hinter `Rolle deaktiviert, Neuaktivierung fehlgeschlagen`. | `-RoleActivationDurationMinutes` angeben (kürzer als die Höchstdauer der PIM-Richtlinie, mehr als 15 Minuten) und den Lauf neu starten. Das Skript rät keine Dauer und sendet nicht erneut. |
| PIM-Aktivierung abgelehnt (`ExpirationRule`) mit `-RoleActivationDurationMinutes` | Der Tenant lässt die vorgegebene Dauer nicht zu: Sie liegt über der Höchstdauer der PIM-Richtlinie, oder die Berechtigung (eligible) endet früher. Die Meldung nennt die Antwort des Tenants; der Tenant ist Failed. | Eine kürzere Dauer vorgeben oder `-RoleActivationDurationMinutes` weglassen, dann legt der Tenant sie fest. |
| PIM-Aktivierung abgelehnt (`MfaRule`, `TicketingRule`, `JustificationRule`) | Die PIM-Richtlinie des Tenants stellt Bedingungen. | Mit MFA anmelden, Begründung oder Ticket angeben, oder die Rolle vorher im Portal aktivieren. |
| `Die vorgegebene Aktivierungsdauer von N Minuten ... genügt nicht` | `-RoleActivationDurationMinutes` beträgt höchstens 15 Minuten; nach der zweiten Anmeldung blieben nie mindestens 15 Minuten. | Vorgabe erhöhen oder weglassen. Es wurde nichts aktiviert oder deaktiviert. |
| `... ist aktiv und endet in N Minuten ... Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole` | Die Rolle ist eine PIM-Aktivierung mit weniger als 15 Minuten Restlaufzeit, und `-RenewExpiringRole` fehlt. | Die Rolle im Entra Admin Center deaktivieren und das Skript erneut starten (es aktiviert sie dann selbst), oder das Skript mit `-RenewExpiringRole` starten. Es wurde nichts deaktiviert. |
| `... ist aktiv, endet in N Minuten ..., und das Skript kann sie nicht erneuern` | Die Rolle endet in unter 15 Minuten, ist aber keine PIM-Aktivierung (`assignmentType` ist `Assigned` oder nicht erkennbar). | Ein Administrator verlängert die Zuweisung, oder die Rolle wird als berechtigt (eligible) vergeben. Es wurde nichts deaktiviert. |
| `... wurde erst vor N Minuten aktiviert ... Bitte noch M Minuten warten` | Die Rolle endet in unter 15 Minuten, aber PIM erlaubt das Deaktivieren erst 5 Minuten nach dem Beginn der Aktivierung. | M Minuten warten, Lauf neu starten. Es wurde nichts deaktiviert. |
| `Rolle deaktiviert, Neuaktivierung fehlgeschlagen` | Die Erneuerung (`-RenewExpiringRole`) deaktivierte die Rolle, die Neuaktivierung scheiterte (verlangte Dauer, Richtlinie, MFA, Genehmigung, abgelaufene Berechtigung). Die Rolle ist nicht mehr aktiv. | Ursache in der Meldung beheben; die Rolle im Entra Admin Center aktivieren oder den Lauf neu starten. |
| Einladungen im Master deaktiviert | `canReceiveInvitations = false`. | Im Master aktivieren, erneut starten. |
| „Restlaufzeit … nur N Minuten" | Nach Anmeldung und Rolle bleiben weniger als 15 Minuten, begrenzt durch Token oder Rolle (auch die vom Tenant festgelegte Aktivierungsdauer kann kurz sein). Eine bald ablaufende PIM-Aktivierung erneuert das Skript vorher nur mit `-RenewExpiringRole`. | Neuen Lauf starten. Betrifft es den Master, sind alle offenen Member betroffen. |
| Member in mehreren Gruppen, in keiner Gruppe, oder keine Templates | Konfiguration oder Master unvollständig. | Konfiguration korrigieren; `New-GovernancePolicyTemplate.ps1 -TenantGroup <Präfix>` ausführen. |
| Verwaiste oder leere Beziehungen gefunden, `Mit -Confirm:$false wird nicht nachgefragt, und nichts wird beendet` | `-Confirm:$false` oder eine nicht interaktive Sitzung: Das Skript fragt nie nach und beendet nichts. | Ohne `-Confirm:$false` in einer interaktiven Sitzung starten ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)). |
| Meldungen zum Beenden (Scope, Rolle zum Beenden, Selbstaussperrung, `PATCH abgelehnt`) | Siehe die Tabelle im Abschnitt zum Beenden. | [Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen) |
| „… liegt bereits ein offener Request vor" | Ein früherer Lauf hat einen Request angelegt, der nicht angenommen wurde. | Request im Member annehmen, ablehnen oder ablaufen lassen, erneut starten. |
| Schutzschalter (Circuit Breaker) geöffnet | Mehrere HTTP-Fehler hintereinander in diesem Tenant. | Ursache der vorherigen Fehler beheben, Member neu starten. |
| Die Konsole zeigt weniger als die Logdatei (etwa keine `Governance-Lesezugriff`-Zeilen, keine Tabelle des Template-Plans, kein Fehlertext von v1.0) | Detailzeilen stehen nur in der Logdatei. | Mit `-LogPath` in die Logdatei schauen oder mit `-Diagnostic` starten ([Konsolenausgabe](#konsolenausgabe)). |
| Statt der Symbole stehen `[OK]`, `[WARN]` und Kürzel, keine Farben | ASCII-Rückfall: umgeleitete Ausgabe, `NO_COLOR` gesetzt, `TERM=dumb` oder ein Host, der die Zeichen nicht sicher darstellt. | Gewollt. Für Symbole und Farben in einer echten Konsole starten, `NO_COLOR` entfernen. |
| Symbole oder Rahmen erscheinen als Kästchen oder `?` | Die Schriftart des Terminals enthält die Zeichen nicht. | Andere Schriftart wählen (etwa Cascadia Mono) oder mit `NO_COLOR=1` den ASCII-Rückfall erzwingen. |

## Grenzen

- **Beenden gibt es nur nach einem ausdrücklichen Ja** und nur für Orphan und Empty mit `createdType = approvedByAdmin` ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)). Eine veraltete Beziehung (Stale) wird nie beendet, sondern nur über einen neuen Request erneuert; OtherGroup, `default` und `addOnTenant` werden nie beendet. Eine Beziehung kann nicht gelöscht werden: Der Master kann das Beenden nur anfordern, der Member beendet direkt (Skript: `PATCH status = terminated` im Member). Das Beenden löscht, was bei der Erstellung der Beziehung bereitgestellt wurde, und ist nicht umkehrbar. Es läuft nur nach fehlerfreiem Anlegen, Annehmen und Prüfen der Requests, mit `TenantGovernance-Relationship.ReadWrite.All` im Member und der Rolle Tenant Governance Relationship Administrator (ersatzweise Global Administrator; Tenant Governance Administrator genügt nicht).
- Ein vorhandener offener Request (PendingRequest) wird weder ersetzt noch angenommen; sein Member ist Failed.
- Das Anlegen der Requests bricht beim ersten Fehler ab. Bereits angelegte Requests werden noch angenommen und geprüft.
- Eine Beziehung kann sich auf mehrere Templates mit derselben Rolle stützen. Wird die Rolle aus einem Template entfernt, bleibt der Zugriff bestehen, solange eine andere Beziehung ihn trägt.
- Jede Anmeldung ist interaktiv. Ist der Administrator eines Members eine andere Person, muss sie die Anmeldung durchführen.
- Ein Master-Konto, das sich per Delegation am Member anmeldet, hat dort kein Rollenende, das das Skript kennt: Es zählt nur das Token. Das Skript erkennt die Rolle nur, wenn die Master-Sitzung ihre ID ermittelt hat.
- Nur mit `-ConfigurationPath` läuft Phase 2.
- Es wird nichts auf die Festplatte geschrieben, außer der optionalen Logdatei.

## Getestet und nicht getestet

**Live getestet** (Lab: ein Master, ein Member, Gruppe Bank):

- **Vollständiger Lauf von null** (zweimal): Member ohne Beziehung (Modus onboarding), beide Rollen nur berechtigt, daher 4 Anmeldungen. Einladung gesendet und im Master bestätigt, Template erkannt (Missing), Request angelegt, im selben Member-Fenster angenommen, Beziehung aktiv mit erwarteter `policyId` und Version, Ergebnis Ready, Created 1. Einmal mit neu angelegter, einmal mit wiederverwendeter Einladung.
- Läufe mit bereits aktiven Rollen: 1 Anmeldung je Tenant.
- Wiederholung: Current, kein neuer Request.
- Verhalten von Microsoft (manuell im Portal und in Graph): mehrere Requests je Einladung, eine Beziehung je Template, Update in place mit gleicher Beziehungs-ID, Template löschen ändert die Beziehung nicht, `policySnapshot.version` ist vorhanden.
- Abbruch der Anmeldung und Anmeldung mit einem gesperrten Konto stoppen sauber vor dem ersten Graph-Aufruf.

**Offline getestet** (Pester mit simulierten Tenants): alle Klassen des Abgleichs, Rollenwahl für Master und Member, zweite Anmeldung, falsches Konto, falscher Tenant, fehlende Scopes, `-WhatIf`, Fehler bei einem Member ohne Abbruch des Stapels, keine Tokens in Ausgabe, Log und Ergebnis. Die Aktivierung ohne eigene Dauer (kein `scheduleInfo`, Restlaufzeit aus dem Ende der entstehenden Zuweisung) und mit `-RoleActivationDurationMinutes` (`scheduleInfo` mit der Dauer), für Master, Member und den Global-Administrator-Rückfall; der Stopp mit `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben` bei HTTP 400 wegen der Dauer (ohne zweiten Versuch und ohne geratenen Wert); die Ablehnung einer vorgegebenen Dauer durch `ExpirationRule` mit der Antwort des Tenants; dass das Skript die PIM-Richtlinie nie liest. Die Erneuerung einer bald ablaufenden Rolle mit `-RenewExpiringRole` für Master, Member und den Global-Administrator-Rückfall (Erneuerung vor dem ersten Governance-Aufruf, zweite Anmeldung, Stopp ohne den Schalter mit dem Hinweis, im Portal zu deaktivieren, Stopp bei `Assigned`, bei weniger als 5 Minuten seit dem Beginn und bei unbekanntem `assignmentType`, fehlgeschlagenes `selfDeactivate`, von der ExpirationRule abgelehntes `selfActivate`, eine verlangte Dauer bei der Neuaktivierung, `-WhatIf`). Die Form der Graph-Antworten ist dabei nachgebildet. Ein Master-Konto im Member (Delegation): die Rolle aus `wids` für Tenant Governance Administrator und, mit WARNING und in der festen Reihenfolge, für Global Administrator, ohne `/me`, PIM-Aufruf, Aktivierung und zweite Anmeldung; die Restlaufzeit allein aus `exp` mit der 15-Minuten-Regel; `RoleUsed` mit `(Delegation)` und `RoleActivated` `false`; der Stopp mit der Meldung bei einer Rolle, die nicht im Token steht (mit dem Log der Rollen-IDs im Token); der Weg über die HTTP-400-Antwort, wenn das Token keinen `idp` trägt; ein Member-Konto mit Benutzerobjekt und jedes andere Konto (Gast eines dritten Tenants, Microsoft-Konto) unverändert über PIM, auch mit der Rolle schon im Token; die Rollen-IDs aus den Abfragen der Master-Sitzung (PIM-Zuweisungen, Snapshots der Beziehungen, Templates) und ihre Leerung je Lauf; `-WhatIf`; keine Tokens in Log und Ergebnis. Das Beenden verwaister und leerer Beziehungen: die Auswahl (Orphan und Empty mit `approvedByAdmin`; nie OtherGroup, `default`, `addOnTenant`; nichts ohne gelesene Template-Liste; auch eine Gruppe ohne Template), der Wortlaut der Rückfrage, Vorgabe Nein, die Zusatzzeile, `-WhatIf` (nur Auflistung), `-Confirm:$false` und eine nicht interaktive Sitzung (nichts gefragt, nichts beendet, WARNING), die Reihenfolge (Rückfrage vor Anmeldung und Request, Beenden nach der Prüfung), die Rolle zum Beenden über Delegation (Relationship Administrator, Global Administrator mit WARNING, Tenant Governance Administrator allein reicht nicht) und über PIM (beide Rollen aktiviert, eine zweite Anmeldung; dieselbe Rolle nur einmal; Ablauf der Rolle; fehlgeschlagene Aktivierung), der fehlende optionale Scope, ein abgelehnter PATCH (Status, `error.code`, `error.message`, kein beta), die Prüfung im Master mit Timeout, der Schutz vor Selbstaussperrung (Rollenwahl nach Snapshot, Reihenfolge, letzte Beziehung), die Zählwerte `Terminated` und `TerminationFailed`, Ready mit WARNING bei einer Gruppe ohne Template, die erneute Prüfung an frisch gelesenen Templates vor dem Beenden (Empty mit inzwischen gefüllten Rollen, Orphan mit jetzt vorhandenem Template, geänderte `policyId`, nicht mehr aktive Beziehung, Lesefehler, kein Template geliefert), eine gescheiterte zweite Anmeldung, die nur die Rolle zum Beenden betrifft (der Member läuft mit Phase 2 weiter), die Erkennung einer nicht interaktiven Sitzung (ohne Benutzeroberfläche, `-NonInteractive`, umgeleitete Eingabe der Konsole) und dass keine Tokens in Log, Meldung oder Ergebnis stehen. Die Konsolenausgabe (mit nachgebildeter Konsole, nicht in einem echten Terminal): Banner und Zuordnung der Symbole zu den Levels, der ASCII-Rückfall bei umgeleiteter Ausgabe, mit `NO_COLOR`, `TERM=dumb`, unbekanntem Host und nicht abbildender Kodierung, dass kein Farb- oder Rahmenzeichen in der Logdatei steht, der Rahmen mit den Gruppennamen des Snapshots (auch mit fehlendem Namen), die Zusammenfassung mit der Zeile `Anmeldungen`, der Hinweis vor jeder Anmeldung, die einmalige Zeile zum Rückfall auf beta, `aktiv (Version v)` ohne `Stale` nach einer Erneuerung, die Detailzeilen (nur Logdatei, mit `-Diagnostic` auch Konsole), dass keine Tokens in der Konsolenausgabe stehen und dass die Ergebnisobjekte unverändert bleiben.

**Nicht getestet:**

- Stale (Erneuerung einer bestehenden Beziehung nach einer Template-Änderung) im Skript.
- Mehrere Templates und mehrere Member in einem Lauf.
- Die Gruppen Inhouse (`Atr`) und Resource (`Rss`).
- PendingRequest, Orphan und Empty im echten Tenant.
- Rückfall auf Global Administrator, Rollen aus einer Gruppenzuweisung (`GOV-PIE-*`), PIM-Richtlinien mit Genehmigung oder Ticket.
- **`selfActivate` ohne `scheduleInfo` live.** Dass der Tenant einen Request ohne Dauer annimmt und welche Dauer er dann festlegt, ist nicht geprüft; die bisherigen Live-Läufe aktivierten mit einer Dauer (Standard 60 Minuten der Vorgängerversion). Die Dokumentation von Microsoft zeigt `scheduleInfo` im Beispiel für `selfActivate`. Auch der Wortlaut der Ablehnung ist offen: das Skript erkennt sie an HTTP 400 mit `ExpirationRule`, `scheduleInfo`, `expiration`, `duration` oder `Dauer` im Text; eine andere Ablehnung zeigt es mit der Antwort des Tenants, aber ohne den Hinweis auf `-RoleActivationDurationMinutes`.
- Die Erneuerung einer Rolle live: `selfDeactivate` ohne `scheduleInfo`, das Verschwinden der aktiven Zuweisung und die Neuaktivierung unmittelbar danach, die 5-Minuten-Grenze von PIM (`ActiveDurationTooShort`), und dass `assignmentType = Activated` live genau die PIM-Aktivierungen kennzeichnet, auch bei gruppenbasierter Berechtigung. Die Dokumentation von Microsoft nennt nur `Assigned` oder `Activated` und für Aktivierungen die verknüpfte Berechtigung (`activatedUsing`); das Skript fragt `activatedUsing` nicht ab.
- Conditional Access mit der Anmeldung über die Engine, Rolle ohne Enddatum, Tokenlaufzeit über 90 Minuten.
- **Ein Master-Konto im Member live (GDAP).** Der Inhalt von `wids` und der Claim `idp` eines delegierten Tokens sowie der Lesezugriff auf die Tenant-Governance-API, die Einladung und die Annahme (`PATCH`) mit einem delegierten Global Administrator sind nicht geprüft. Einzelheiten stehen in [Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap).
- Ob `-Confirm:$false` und die Rückfrage in jeder Konsole wie erwartet arbeiten.
- **Beenden live** (nichts davon ist gegen einen echten Tenant geprüft): Body und Statuscode von `PATCH ... { "status": "terminated" }`, ob ein delegierter Global Administrator `terminated` setzen darf, die Propagationszeit, ob die Rolle im Member nach dem Beenden verschwindet, und was die zusätzliche Rollen-ID im delegierten Token bedeutet. Einzelheiten stehen in [Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen).
- **Konsolenausgabe in echten Terminals.** Ob Symbole, Rahmen und Farben in Windows Terminal, in der Konsole von Windows, im Terminal von VS Code und unter ConPTY wie erwartet erscheinen, hängt von der Schriftart und vom Host ab und ist nur mit nachgebildeten Werten geprüft (die Erkennung `Get-ConsoleStyle`). Die Auswahl des Unicode-Modus beruht auf dem Hostnamen (`ConsoleHost`, `Visual Studio Code Host`) und, unter Linux und macOS, auf der Ausgabekodierung. Die Breite der Banner ist fest (60 Zeichen); in einem schmaleren Fenster bricht die Zeile um.
- **Welches Feld des Snapshots den Gruppennamen trägt.** Das Skript nimmt `groupDisplayName` der Rollenzuweisung an (so liefert das Template im Master), sonst `group.displayName`, sonst die Gruppen-ID. Wie der Snapshot der Anfrage im Member den Namen live liefert, ist nicht geprüft.
- **Rückfrage vor der Annahme.** Text und Menü von `ShouldProcess` erzeugt der Host; das Skript enthält keinen eigenen Rückfragetext. Zeigt der Host im Menü ein doppeltes `[A]`, bleibt es unverändert.

## Offene Entscheidungen

- Beta für das Anlegen der Requests: v1.0 lehnt den Schlüssel live ab. Reihenfolge und Dauer der Abhängigkeit mit Lennart klären.
- Soll ein vorhandener offener Request mit passender Version angenommen werden, statt den Member als Failed zu melden?
- Umgang mit leeren Templates: Die Beziehung bleibt ohne Rollen aktiv, bis der Operator das Beenden bestätigt (Rückfrage, Vorgabe Nein).
- Soll `RoleAssignmentSchedule.ReadWrite.Directory` im Consent bleiben, oder aktivieren Operatoren die Rolle immer vorher im Portal?
- Aktivierungsdauer: Atruvia nennt 2 Stunden. Das Skript sendet ohne `-RoleActivationDurationMinutes` keine Dauer und liest die PIM-Richtlinie nie; ob die Rolleneinstellungen der Tenants dann 2 Stunden ergeben, ist live zu prüfen.
- Erneuerung einer Rolle: Das Skript prüft vor `selfDeactivate` weder die Berechtigung (eligible, Ende der Berechtigung) noch die PIM-Richtlinie. Scheitert die Neuaktivierung, ist die Rolle deaktiviert. Soll `-RenewExpiringRole` deshalb `-RoleActivationDurationMinutes` verlangen, falls ein Tenant ohne Dauer ablehnt?
- Schriftliche Bestätigung für die Engine und für die Weiterverwendung des beta-Endpunkts.
