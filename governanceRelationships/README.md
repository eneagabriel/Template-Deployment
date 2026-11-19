# Governance Relationships

## Automatisierter Governance-Handshake (Phase 1)

Das Skript `Invoke-GovernanceHandshake.ps1` automatisiert den ersten Schritt des Handshakes zwischen dem **Master** (Governing Tenant) und einem **Member** (Governed Tenant). Alle Begriffe und Aufrufe stehen in der Hilfe des Skripts (`Get-Help .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -Full`).

```text
1. Member  -> Master   Governance-Einladung senden            (Phase 1, implementiert und offline geprüft)
2. Master  -> Member   Governance Request mit Template senden  (Phase 2, nicht umgesetzt)
3. Member              Request annehmen, Beziehung besteht     (Phase 2, nicht umgesetzt)
```

**Stand:** Phase 1 ist implementiert und offline geprüft. Eine Live-Validierung steht noch aus. Phase 1 endet vor dem Erzeugen des Governance Requests; Request, Annahme, Abgleich der Beziehungen und Terminierung fehlen. Die Konfiguration `governanceRelationships\<Master>\governanceRelationships.json` wird nur gelesen (Liste der Member). Beziehungs-IDs werden nicht dauerhaft gespeichert, sondern bei Bedarf aus Microsoft Graph ermittelt; ob sie sich bei einer Aktualisierung ändern, ist noch nicht live verifiziert. Der Zustand liegt in Microsoft Graph.

### Voraussetzungen

- PowerShell 7.2 oder neuer und das Modul `Microsoft.Graph.Authentication`.
- Die einmalige Administratoreinwilligung aus dem folgenden Abschnitt muss je Tenant bereits erteilt sein.
- Aktive oder in PIM aktivierbare (`eligible`) Rolle **Tenant Governance Administrator** im Master und im jeweiligen Member (direkt oder über eine rollenzuweisbare Gruppe wie `GOV-PIE-*`). Ist die Rolle beim Anmelden noch nicht aktiv, aktiviert das Skript sie automatisch über PIM (`selfActivate`). Im Master wird ersatzweise auch **Tenant Governance Relationship Administrator** akzeptiert. Fehlt sowohl eine aktive als auch eine aktivierbare Zuweisung, bricht das Skript mit einem Fehler ab. Zuverlässiger ist es, die Rolle im Entra Admin Center zu aktivieren, **bevor** das Skript die erste Anmeldung durchführt: Ein Token enthält nur Rollen, die bei seiner Ausstellung aktiv waren (siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role)). Auch das hilft nur, solange der Windows-Anmeldebroker kein älteres Token zwischengespeichert hat; mit `-UseDeviceCode` entfällt diese Einschränkung.
- Im Master sind Einladungen aktiviert (`canReceiveInvitations = true`; Standard: aus). Das Skript liest die Einstellung nur und bricht ab, wenn sie aus ist.
- Je Tenant ein Konto mit interaktiver Anmeldung (mit MFA, sofern die PIM-Richtlinie bei der Aktivierung MFA verlangt). Zur tatsächlichen Anzahl der Anmeldungen siehe den folgenden Hinweis.

### Einmalige Administratoreinwilligung (je Tenant)

Das Skript verwendet die delegierte Anwendung **Microsoft Graph Command Line Tools**. Für die angeforderten Berechtigungen ist im Master und in jedem Member-Tenant einmal eine Administratoreinwilligung erforderlich. Insbesondere betrifft das die `TenantGovernance-*`-Berechtigungen sowie `RoleEligibilitySchedule.Read.Directory` und `RoleAssignmentSchedule.ReadWrite.Directory`. Eine Person, deren berechtigende Rolle nur `eligible` und noch nicht aktiviert ist, kann die tenantweite Einwilligung nicht erteilen.

Empfehlung für den ersten Lauf in einem Tenant: Ein Konto mit aktiver, für die Administratoreinwilligung ausreichender Rolle führt den Anmeldedialog aus und aktiviert **Im Namen Ihrer Organisation zustimmen** (`Consent on behalf of your organization`). Danach entfällt dieser Consent-Dialog für weitere Benutzer des Tenants. Alternativ kann eine hierfür berechtigte Administratorperson eine ausstehende Anforderung unter **Entra Admin Center > Enterprise-Anwendungen > Administratoreinwilligungsanforderungen** genehmigen.

Wichtig:

- Die Einwilligung erteilt keine Entra-Rolle. Das ausführende Konto braucht zusätzlich die aktive oder aktivierbare Rolle **Tenant Governance Administrator** (im Master ersatzweise **Tenant Governance Relationship Administrator**).
- Kann ein Konto nur die Administratoreinwilligung erteilen, aber besitzt keine für den Handshake akzeptierte Rolle, beendet das Skript die Ausführung nach erfolgreicher Anmeldung beim Rollencheck. Das ist kein fehlgeschlagener Consent.
- Die Einwilligung gilt für die Anwendung **Microsoft Graph Command Line Tools** und für alle im Skript angeforderten Berechtigungen, auch für Berechtigungen der späteren Phase 2.
- Die Berechtigungen sind delegiert. Jeder Benutzer kann nur Vorgänge ausführen, die seine eigene aktive Rolle und seine eigene Zuweisung erlauben.
- Die Einwilligung ist je Tenant erforderlich, auch im Master.

### Hinweis zur Anzahl der Anmeldungen

Sind alle benötigten Rollen bereits aktiv, ist pro Tenant im Zielablauf eine interaktive Anmeldung vorgesehen (`N + 1` für einen Master und `N` Member). Aktiviert das **Skript** eine Rolle selbst, enthält das zuvor ausgestellte Token sie nicht, und der Windows-Anmeldebroker liefert bei einer erneuten Anmeldung dasselbe Token zurück (im Lab beobachtet). Es gibt zwei Wege:

- **Ohne `-UseDeviceCode`** bricht das Skript nach einer eigenen Aktivierung mit einer Anweisung ab (nächster Abschnitt). Die Rolle sollte deshalb **vor dem Start** im Entra Admin Center aktiviert werden. Das genügt allerdings nur, solange der Windows-Broker kein vor der Aktivierung ausgestelltes Token zwischengespeichert hat (im Lab war das Token etwa 24 Stunden gültig). Nur wenn das Token die Rolle enthält, bleibt es bei einer Anmeldung je Tenant.
- **Mit `-UseDeviceCode`** meldet das Skript per Gerätecode am Broker vorbei an und erhält immer ein neues Token. Aktiviert es eine Rolle selbst, folgt in diesem Tenant genau **eine** weitere Gerätecode-Anmeldung; im ungünstigsten Fall sind das `2 × (N + 1)` Anmeldungen.

Der Anmeldedialog (WAM-Fenster oder, bei `-UseDeviceCode`, der Browser für den Gerätecode) kann hinter anderen Fenstern liegen. Er muss in den Vordergrund geholt und vollständig abgeschlossen werden; wird er abgebrochen, endet der Vorgang. Innerhalb des Aktivierungszeitraums kann derselbe Lauf erneut gestartet werden: Ist die Rolle dann bereits aktiv, entfällt die PIM-Aktivierung. Ob der erneute Lauf ein Token mit der Rolle erhält, hängt ohne `-UseDeviceCode` davon ab, ob der Windows-Anmeldebroker noch ein älteres Token zwischengespeichert hat (nächster Abschnitt).

### Rolle aktiv, aber HTTP 403 (`Insufficient directory role`)

Zeigt PIM die Rolle als aktiv, der Tenant-Governance-Dienst lehnt den Aufruf aber mit `HTTP 403`, `error.code = forbidden` und `Insufficient directory role. One of the following roles is required: ...` ab, enthält das Zugriffstoken die Rolle nicht. Rollen stehen im Claim `wids` und werden nur bei der Ausstellung eines Tokens übernommen. Die PIM-Aufrufe des Skripts (aktive und aktivierbare Rollen, `selfActivate`) funktionieren trotzdem, weil sie den aktuellen PIM-Zustand lesen; daher meldet das Skript die Rolle als aktiv und scheitert erst beim ersten Tenant-Governance-Aufruf.

Der Windows-Broker (WAM) liefert bei einer erneuten Anmeldung das zwischengespeicherte Token zurück. Mit der Standardanwendung **Microsoft Graph Command Line Tools** ist WAM nicht abschaltbar: `Set-MgGraphOption -DisableLoginByWAM` wirkt nur mit eigener `ClientId`. `Disconnect-MgGraph` leert nach der Microsoft-Dokumentation nur den Cache des Prozesses (bei `CurrentUser` zusätzlich den persistierten MSAL-Cache), nicht den Broker.

**Live beobachtet (Lab, SDK 2.41.1):** Der Broker lieferte über mehrere Läufe und drei PIM-Aktivierungen hinweg dasselbe Token. Es war etwa 24 Stunden gültig und vor der ersten Aktivierung ausgestellt (`iat` 11:33 UTC, `exp` am nächsten Tag 11:38 UTC); `wids` enthielt die Rolle nicht, obwohl PIM sie als aktiv zeigte. Dass der Claim über `OutputType HttpResponseMessage` lesbar ist, ist damit ebenfalls belegt. Aktivierte das Skript die Rolle selbst, brach es wie vorgesehen mit der Anweisung ab (Token 11:33 UTC, Rolle ab 15:29 UTC).

**`Disconnect-MgGraph -SignOutFromBroker` ist keine verlässliche Abhilfe** (aus Quelltext und installierten DLLs abgeleitet, nicht live bestätigt): Der SDK (2.41.1) fragt zum Entfernen der Konten `GetAccountsAsync()` eines MSAL-Clients mit Standard-`BrokerOptions` ab. Der Windows-Broker von MSAL (4.90) liefert Konten nur, wenn `ListOperatingSystemAccounts` aktiviert ist; sonst gibt er sofort eine leere Liste zurück (Protokollzeile „ListWindowsWorkAndSchoolAccounts option was not enabled“). `Microsoft.Graph.Authentication.Core.dll` setzt diese Option nicht. Es wird dann kein Konto entfernt, und der Befehl bleibt folgenlos. Das Skript empfiehlt ihn deshalb nicht mehr und führt ihn nie aus.

Verhalten des Skripts:

- Nach der Rollenprüfung (bereits aktiv oder frisch aktiviert) liest das Skript den Claim `wids` lokal und vergleicht den Ausstellungszeitpunkt `iat` des Tokens sekundengenau mit dem Beginn der Rolleninstanz. Dafür genügt ein zusätzlicher `GET /me`; der Tokenwert wird nie ausgegeben oder gespeichert.
- Enthält das Token die Rolle, geht der Lauf normal weiter.
- Fehlt die Rolle und wurde das Token **nachweislich vor der Rolle ausgestellt** (nach einer Aktivierung durch das Skript immer; sonst liegt `iat` vor dem Beginn der Rolle):
  - **Mit `-UseDeviceCode`** meldet das Skript einmalig per Gerätecode neu an und prüft das neue Token erneut. Es enthält die inzwischen aktive Rolle (erwartet, live noch nicht gesehen); der Lauf geht weiter. Bleibt die Rolle trotzdem aus, ohne dass das neue Token nachweislich zu alt wäre, gibt es nur eine Warnung.
  - **Ohne `-UseDeviceCode`** **bricht das Skript ab**, bevor ein Tenant-Governance-Aufruf gesendet wird. Im Member-Fenster steht dann `status = failed`. Die Meldung nennt Ausstellungs- und Ablaufzeit des Tokens sowie den Aktivierungszeitraum der Rolle (jeweils UTC und Ortszeit), ob Abwarten hilft (nur wenn das Token bald und vor dem Ende der Rolle abläuft) und die Abhilfe. Die Rolle bleibt aktiv; nach der Abhilfe genügt ein erneuter Start. Eine automatische Erneuerung über den Broker gibt es nicht, weil er dasselbe Token liefern würde und der Abbruch des zusätzlichen Fensters den Lauf beendet.
- Fehlt die Rolle, ohne dass das Token nachweislich älter ist (etwa bei einer Zuweisung über eine Gruppe, deren Beginn nicht dem Zeitpunkt der Aktivierung entspricht), gibt das Skript nur eine Warnung aus und läuft weiter. Die Antwort des Dienstes entscheidet; eine spätere 403-Meldung beginnt mit dem echten `error.code` und `error.message` und ergänzt die Diagnose.
- Ist der Claim mit dem installierten SDK nicht lesbar, bleibt es beim früheren Verhalten: einmalige Tokenerneuerung und Wiederholungen mit Backoff bei einem 403 direkt nach einer Aktivierung.
- Die Prüfung ist lokal; maßgeblich bleibt die Antwort des Dienstes.

Abhilfe, in der Reihenfolge der Empfehlung:

1. **`-UseDeviceCode`** (Lab): Das Skript, gegebenenfalls erneut, mit dem Schalter starten. Die Rolle bleibt nach dem Abbruch aktiv, solange der Aktivierungszeitraum läuft.

   ```powershell
   .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -UseDeviceCode
   ```

   Die Anmeldung läuft im Master und in jedem Member-Fenster per Gerätecode: Der Code erscheint im jeweiligen Fenster, wird im Browser unter `https://microsoft.com/devicelogin` eingegeben, und dort wird das Konto gewählt. Die Kontohinweise (`-GoverningLoginHint`, `-GovernedLoginHint`) wirken dabei nicht; das Skript vergleicht das angemeldete Konto mit dem Hinweis und warnt bei Abweichung. Das Token kommt am Broker vorbei und ist immer neu. **Grenze:** Sperrt Conditional Access den Gerätecode-Flow (in produktiven Tenants häufig), steht diese Anmeldeart nicht zur Verfügung; die Meldung nennt das.
2. Das Ablaufen des alten Tokens abwarten. Das ist nur sinnvoll, wenn die Meldung es ausdrücklich nennt; bei einem etwa 24 Stunden gültigen Token hilft es nicht.
3. Die Rolle im Entra Admin Center aktivieren, bevor die erste Anmeldung erfolgt. Das genügt nur, solange der Windows-Broker kein vor der Aktivierung ausgestelltes Token zwischengespeichert hat.
4. Eine eigene Anwendungsregistrierung ohne WAM (`Set-MgGraphOption -DisableLoginByWAM`, nur mit eigener `ClientId`): Der Browser-Flow stellt dann immer ein neues Token aus. Das Skript unterstützt das nicht; es widerspricht der bisherigen Vorgabe „keine App-Registrierung“ und ist eine Entscheidung vor Phase 2.

**Test von Null im Lab:** Die Enterprise-Anwendung mit der Anwendungs-ID `14d82eec-204b-4c2f-b7e8-296a70dab67e` im Entra Admin Center unter Enterprise-Anwendungen über die Anwendungs-ID suchen und die Administratoreinwilligung widerrufen oder die Enterprise-Anwendung auf der Seite Eigenschaften löschen; offene Anfragen unter Administratoreinwilligungsanforderungen löschen. Ein Widerruf macht bereits ausgestellte Tokens nicht ungültig, und ein im Windows-Broker zwischengespeichertes Token bliebe bis zum Ablauf gültig; daher den nächsten Lauf mit `-UseDeviceCode` starten. Eine aktivierte PIM-Rolle bleibt bis zum Ablauf aktiv. In jedem beteiligten Tenant wiederholen.

### Aufruf

Ein Member, mit Konto-Hinweis für beide Anmeldungen:

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GoverningLoginHint  = 'admin@master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com'
    GovernedLoginHint   = 'admin@member001.onmicrosoft.com'
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
```

Das Skript meldet sich zuerst nur am Master an (`GoverningLoginHint`). Erst wenn die Master-Prüfungen bestanden sind, öffnet es je Member ein zweites PowerShell-Fenster, das sich mit `GovernedLoginHint` am Member anmeldet. Das ist ein eigener Prozess, weil ein Prozess nur einen Graph-Kontext hält und der Master-Kontext für die spätere Bestätigung der Einladung bestehen bleiben muss. Das Master-Token wird nie für Member verwendet: Auch Aufrufe, die den Member nennen, etwa die Beziehungsliste mit `governedTenantId`, gehen an den **Master**; der Member ist dort nur ein Filterwert, und ohne Beziehung wird eine leere Liste erwartet (noch nicht live gesehen, da der Aufruf bisher an der Rolle scheiterte). Ein HTTP 403 in diesem Schritt betrifft daher die Rolle des Master-Kontos und nicht eine fehlende Beziehung oder Berechtigung im Member.

Mehrere Member mit unterschiedlichen Konten: `GovernedLoginHint` weglassen; das Konto wird dann im Anmeldefenster je Member gewählt.

Mit Gerätecode-Anmeldung (immer ein neues Token, auch wenn der Windows-Broker ein älteres zwischengespeichert hat):

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GoverningLoginHint  = 'admin@master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com'
    GovernedLoginHint   = 'admin@member001.onmicrosoft.com'
    UseDeviceCode       = $true
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
```

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com', 'member002.onmicrosoft.com'
    GoverningLoginHint  = 'admin@master001.onmicrosoft.com'
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
```

Member aus der Konfiguration (alle `tenantPrimaryDomain`-Einträge der Gruppen `tenantGroup*`, ohne Doppelte), zuerst als Vorschau:

```powershell
$params = @{
    GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
    ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf
```

| Parameter | Pflicht | Bedeutung |
| --- | --- | --- |
| `-GoverningTenantFqdn` | ja | Master (FQDN oder Tenant-GUID). |
| `-GovernedTenantFqdn` | ja, ohne `-ConfigurationPath` | Ein oder mehrere Member. Zusammen mit `-ConfigurationPath` wählt der Parameter Member aus der Konfiguration; sie müssen dort stehen. |
| `-ConfigurationPath` | nein | `governanceRelationships.json` des Masters; `governanceTenantPrimaryDomain` muss zu `-GoverningTenantFqdn` passen. |
| `-GoverningLoginHint`, `-GovernedLoginHint` | nein | Konto (UPN) für `-LoginHint`, damit der Windows-Broker kein falsches Konto vorschlägt. `-GoverningLoginHint` gilt für die Anmeldung am Master, `-GovernedLoginHint` für die Anmeldung im jeweiligen Member-Fenster (derselbe Hinweis für alle Member; bei unterschiedlichen Konten weglassen). |
| `-UseDeviceCode` | nein | Meldet im Master und in jedem Member-Fenster per Gerätecode an (`Connect-MgGraph -UseDeviceCode`) statt über den Windows-Broker. Immer ein neues Token am Broker vorbei; nach einer Rollenaktivierung durch das Skript folgt genau eine weitere Anmeldung statt eines Abbruchs. Die Kontohinweise wirken dabei nicht (Abgleich mit Warnung). Nicht nutzbar, wenn Conditional Access den Gerätecode-Flow sperrt. Siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role). |
| `-RoleActivationDurationMinutes` | nein | Standard 60 (Bereich 15 bis 1440). Dauer in Minuten bei automatischer PIM-Aktivierung. Die angeforderte Dauer muss die `ExpirationRule` des jeweiligen Tenants erfüllen. |
| `-RoleActivationJustification` | nein | Begründungstext für die automatische PIM-Aktivierung (Pflicht bei aktivierter `Justification`-Regel). |
| `-RoleActivationTicketNumber`, `-RoleActivationTicketSystem` | nein | Ticketangaben für die PIM-Aktivierung, falls die PIM-Richtlinie eines Tenants `Ticketing` verlangt. |
| `-TimeoutMinutes` | nein | Standard 10. Wartezeit je Wartevorgang (Meldung des Member-Terminals, Sichtbarkeit der Einladung im Master). |
| `-LogPath` | nein | Logdatei (UTF-8, wird fortgeschrieben); Master und Member schreiben in dieselbe Datei. Der tatsächliche Schutz bei parallelen Schreibvorgängen ist unter [Logging](#logging) beschrieben. |
| `-Diagnostic` oder `-Verbose` | nein | Strukturierte Diagnose mit UTC-Zeitstempel, Phase und Prozess-ID. Schreibt Kontext-, Claim-, Graph-, Retry-, PIM-, Modus- und Prozessdaten; lässt den Laufordner bestehen und erzeugt `member-transcript.txt`. Tokenwerte und Bearer-Header werden nie geschrieben. |
| `-WhatIf`, `-Confirm` | nein | Mit `-WhatIf` erfolgen nur die Master-Anmeldung und lesende Aufrufe (inklusive Prüfung der aktiven und aktivierbaren PIM-Rollen); es entstehen weder PIM-Aktivierung noch Member-Terminal, Laufordner oder Einladung. |

### Ablauf

**Master-Terminal** (das Fenster, in dem das Skript gestartet wird, meldet sich einmal an):

1. Parameter prüfen, Member-Liste bilden.
2. `Connect-MgGraph` am Master (`-ContextScope Process`, `-LoginHint`; mit `-UseDeviceCode` stattdessen `-UseDeviceCode` ohne Kontohinweis), danach Kontext prüfen: Tenant-GUID, delegierte Anmeldung, alle Scopes im Token. Bei Abweichung Abbruch.
3. Rolle **Tenant Governance Administrator** (ersatzweise **Tenant Governance Relationship Administrator**) prüfen: Ist sie noch nicht aktiv, aber in PIM als `eligible` zugewiesen, aktiviert das Skript sie automatisch per `selfActivate` und wartet auf die Bereitstellung. Ist weder eine aktive noch eine aktivierbare Zuweisung vorhanden, bricht das Skript sofort ab. Danach prüft es, ob das Zugriffstoken die Rolle im Claim `wids` enthält. Ein nachweislich vor der Rolle ausgestelltes Token (nach einer Aktivierung durch das Skript immer) enthält sie nicht. Mit `-UseDeviceCode` meldet das Skript dann einmalig per Gerätecode neu an; sonst bricht es mit einer Anweisung ab, statt Aufrufe zu senden, die der Dienst ablehnen würde (siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role)).
4. Je Member Tenant-ID auflösen und den **Modus** bestimmen (nur lesend, vor der ersten Member-Anmeldung). Die richtige Grenze ist: Das Vorhandensein einer aktiven Beziehung entscheidet über `onboarding` oder `reconciliation`; die Zuordnung zu einem vom Skript verwalteten Template entscheidet erst über den Abgleichsumfang. Die aktuelle Implementierung filtert diese beiden Fragen noch vor der Modusentscheidung gemeinsam; die erforderliche Trennung ist unter [Offene Code-Korrekturen](#offene-code-korrekturen) dokumentiert.
5. Gibt es Member im Modus `onboarding`, die Einstellung `canReceiveInvitations` prüfen; ist sie aus, bricht das Skript vor dem ersten Member-Terminal ab.
6. Je Member: Laufordner anlegen, Member-Terminal starten, auf den Status warten, die Einladung in Graph bestätigen und den Laufordner aufräumen. Mit `-Diagnostic`/`-Verbose` bleibt der Ordner für die Auswertung erhalten.

**Member-Terminal** (eigener PowerShell-Prozess mit eigenem Anmeldekontext, Fenstertitel nennt den Member):

1. `master-context.json` lesen; die `runId` muss zum Parameter passen.
2. Am Member anmelden; Kontext prüfen. Ist das Konto im Master-Tenant angemeldet, bricht der Member ab.
3. Rolle **Tenant Governance Administrator** prüfen und, falls noch nicht aktiv, automatisch per PIM (`selfActivate`) aktivieren. Fehlt sowohl eine aktive als auch eine aktivierbare Zuweisung, schreibt das Member-Terminal `status = failed` und bricht ab. Wie im Master wird anschließend der Claim `wids` des Tokens geprüft; ein nachweislich zu altes Token führt ohne `-UseDeviceCode` ebenfalls zu `status = failed` mit der Anweisung, bevor eine Einladung angefragt wird. Mit `-UseDeviceCode` (das Member-Terminal übernimmt den Schalter aus `master-context.json`) meldet es stattdessen einmalig per Gerätecode neu an.
4. Modus `onboarding`: Besteht eine gültige Einladung an den Master (`expirationDateTime` in der Zukunft), wird sie wiederverwendet, sonst wird eine neue gesendet.
5. Status in `member-status.json` schreiben (`started`, danach im Onboarding `invited` oder bei Fehler `failed`). Im Reconciliation-Modus wird aktuell nur `started` geschrieben und vom Master als Ergebnis `Ready` interpretiert.
6. **Aktuelles Phase-1-Verhalten:** Der Member beendet seine Graph-Sitzung, sobald die Einladung gemeldet ist. Das Fenster bleibt danach lediglich zur lesbaren Ausgabe bis zur Eingabetaste offen; die Authentifizierung wird dadurch nicht beibehalten. **Für Phase 2 müssen Member-Prozess, Graph-Sitzung und Laufordner bis zur Annahme des Requests bestehen bleiben; erst danach darf der Master den Laufordner löschen.**

**Modi**

| Modus | Bedingung | Member-Terminal | Ergebnis `Status` |
| --- | --- | --- | --- |
| `onboarding` | Es besteht keine aktive Beziehung zwischen diesem Master und Member; unabhängig davon, ob die Beziehung in den Abgleichsumfang fällt | sendet oder verwendet die Einladung | `Invited` nach Bestätigung im Master |
| `reconciliation` | Eine aktive Beziehung zwischen diesem Master und Member besteht bereits | nur Anmeldung, keine Einladung | `Ready` |

Die Zuordnung einer Beziehung zu diesem Skript (`createdType = addOnTenant`, Template `default`, passendes Template) ist eine getrennte Frage für den späteren Abgleich. Eine nicht verwaltete Beziehung darf nicht als Beleg für fehlendes Onboarding gelten. **Die aktuelle Phase-1-Implementierung erfüllt diese Trennung noch nicht:** `Get-MemberPlan` wendet `Test-ManagedRelationship` bereits bei der Modusentscheidung an. Dadurch kann eine vorhandene, aber ausgefilterte Beziehung derzeit fälschlich zu `onboarding` führen. Diese Logik muss vor Phase 2 korrigiert und live validiert werden.

Weitere Ergebniswerte: `Failed` (Fehler, Zeitüberschreitung, Fenster geschlossen) und `Planned` (nur `-WhatIf`). Ein Fehler bei einem Member stoppt den Stapel nicht; die Ausgabe ist je Member ein Objekt (`Member`, `Status`, `InvitationId`, `Duration`; weitere: `Mode`, `InvitationReused`, `DurationSeconds`, `Message`). Der Exitcode ist 1, wenn mindestens ein Member `Failed` ist.

### Laufzustand (JSON-Dateien)

Master und Member tauschen betriebliche Parameter, Konto-Hinweise und Status aus, jedoch **keine Tokens, Passwörter, App-/Client-Secrets oder privaten Schlüssel**. Je Member gilt eine neue `RunId`:

```text
%LOCALAPPDATA%\GovernanceHandshake\<RunId>\
    master-context.json   Master an Member
    member-status.json    Member an Master
    member-transcript.txt nur mit -Diagnostic/-Verbose
```

- `master-context.json`: `runId`, `createdUtc`, `masterTenantId`, `masterTenantFqdn`, `masterTenantName`, `governedTenantFqdn`, `governedTenantId`, `governedLoginHint`, `mode`, `roleActivationDurationMinutes`, `roleActivationJustification`, `roleActivationTicketNumber`, `roleActivationTicketSystem`, `useDeviceCode`.
- `member-status.json`: `runId`, `updatedUtc`, `status`, `memberTenantId`, `memberTenantName`, `roleActivated`, `invitationId`, `expirationDateTime`, `invitationReused`, `error`.
- **Aktuelles Protokoll:** `started`, `invited`, `failed`. Im Reconciliation-Modus akzeptiert der Master derzeit `started` als Bereitschaft und gibt als Ergebnis `Ready` aus. **Ziel für den vollständigen Ablauf:** `started`, `invited`, `ready`, `failed`; der Member schreibt `ready` erst nach erfolgreicher Anmeldung und Rollenprüfung, und der Master wartet im Reconciliation-Modus ausdrücklich auf `ready`. Diese Erweiterung ist noch nicht implementiert.
- Die Dateien werden atomar geschrieben (Temp-Datei, dann Move), UTF-8 ohne BOM. Dateien mit abweichender `runId` werden ignoriert.
- Im Onboarding ist die Datei nur ein Signal: Der Master bestätigt die Einladung in Graph und verlässt sich nicht auf `member-status.json`.
- Die JSON-Dateien können Tenant-FQDNs, Tenant-IDs, den Member-`LoginHint`, eine PIM-Begründung und Ticketangaben enthalten. Konto-, Tenant- und Einladungsdaten können zusätzlich in der optionalen Logdatei, im Transkript oder in der Konsole erscheinen. Diagnoseartefakte sind daher wie Betriebsprotokolle zu behandeln.
- Ohne `-Diagnostic`/`-Verbose` wird der Laufordner im `finally`-Block gelöscht, auch nach Fehlern; nur Pfade der Form `<Basis>\<RunId>` werden gelöscht. In der Diagnose bleibt er bestehen und der Pfad wird ausgegeben.
- Nach einer Zeitüberschreitung beendet der Master das Member-Terminal, damit es später keine Einladung mehr erzeugt. Nach einem gemeldeten Fehler bleibt das Fenster offen, damit die Meldung lesbar ist.

### Logging

Master und Member erhalten bei `-LogPath` denselben Dateipfad. `Write-Log` verwendet für jeden Eintrag `Add-Content` und wiederholt den Schreibversuch bei einem Fehler bis zu dreimal mit 100 beziehungsweise 200 Millisekunden Pause. Es gibt **keinen prozessübergreifenden Mutex, kein Lock-Objekt und keine globale Sequenzierung**. Ein dauerhafter Schreibfehler wird nur als Warnung ausgegeben und beendet den Handshake nicht. Parallele Einträge können daher nicht als vollständig geordnet oder verlustfrei garantiert werden. Soll die Protokolldatei als belastbarer Nachweis dienen, muss die Implementierung vor Phase 2 entweder prozessspezifische Dateien verwenden oder gemeinsame Schreibzugriffe explizit synchronisieren.

`-Diagnostic` und `-Verbose` ergänzen jeden Diagnoseeintrag um UTC-Zeitstempel, Phase (`Master`/`Member`) und Prozess-ID. Erfasst werden der Graph-Kontext (`Account`, `TenantId`, `ClientId`, `AuthType`, `TokenCredentialType`, `ContextScope`, `AppName`, `Scopes`), ausgewählte JWT-Claims (`tid`, `upn`, `appid`, `scp`, `wids`, `amr`, `iat`, `exp`), Graph-Methode/-URI/-Status/-Request-IDs/-Laufzeit, Retry-Grund und -Wartezeit, PIM-Instanzen und Aktivierungsstatus, Modusfilter sowie Member-Prozessstart. Die Ausgabe unterscheidet nicht zuverlässig zwischen einer stillen Broker-Anmeldung und einem interaktiven Dialog; deshalb steht zusätzlich ein als Heuristik gekennzeichneter `PromptHint` mit der Sign-in-Dauer in der Diagnose. Der installierte Microsoft.Graph.Authentication-Build unterstützt `OutputType=HttpResponseMessage`, `SkipHttpErrorCheck`, `StatusCodeVariable` und `ResponseHeadersVariable`. Wenn der SDK-Response keine lesbare Authorization-Zeile enthält, wird die lokale Claims-Auswertung als Grenze protokolliert und der Handshake fortgesetzt. Tokenwerte und Bearer-Header werden in Console, Log, Transkript, Laufordner und Fehlertext redigiert.

### Berechtigungen und API-Versionen

Alle Berechtigungen sind delegiert; es gibt keine App-Registrierung und kein Secret. Alle Aufrufe nutzen ausschließlich Microsoft Graph **v1.0** (keine Beta-Endpunkte):

| Aufruf | Version | Tenant | Berechtigung |
| --- | --- | --- | --- |
| `GET /me` | v1.0 | Master, Member | `User.Read` |
| `GET /roleManagement/directory/roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member | `RoleAssignmentSchedule.ReadWrite.Directory` |
| `GET /roleManagement/directory/roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member | `RoleEligibilitySchedule.Read.Directory` |
| `POST /roleManagement/directory/roleAssignmentScheduleRequests` (`selfActivate`) | v1.0 | Master, Member | `RoleAssignmentSchedule.ReadWrite.Directory` |
| `GET /directory/tenantGovernance/settings` | v1.0 | Master | `TenantGovernance-Setting.Read.All` |
| `GET /directory/tenantGovernance/governanceRelationships` | v1.0 | Master | `TenantGovernance-Relationship.Read.All` |
| `GET /directory/tenantGovernance/governanceInvitations` | v1.0 | Master, Member | `TenantGovernance-Invitation.Read.All` (Member: `...ReadWrite.All`) |
| `POST /directory/tenantGovernance/governanceInvitations` | v1.0 | Member | `TenantGovernance-Invitation.ReadWrite.All` |

Zusätzlich fordert der Master `TenantGovernance-Request.ReadWrite.All` und `TenantGovernance-PolicyTemplate.Read.All` sowie der Member `TenantGovernance-Request.ReadWrite.All` an. Sie werden erst in Phase 2 genutzt. Dass dieselbe Sitzung für Request und Annahme wiederverwendet werden kann und keine zweite Member-Anmeldung nötig ist, ist das Ziel der Phase-2-Architektur; Broker-, MFA-, Conditional-Access- und Tokenverhalten bleiben live zu prüfen.

Die vorgezogene Phase-2-Berechtigung vergrößert den Consent-Dialog. Insbesondere wird `RoleAssignmentSchedule.ReadWrite.Directory` von Entra ID als Lesen, Aktualisieren und Löschen aktiver Rollenzuweisungen beschrieben, obwohl das Skript sie hier für Prüfung und `selfActivate` verwendet. Vor dem Customer-Rollout ist mit Lennart zu entscheiden, ob dieser Umfang akzeptabel ist oder Phase 1 zunächst nur die Berechtigungen der ersten Phase anfordern soll.

Die Listen filtern serverseitig nur nach `governedTenantId` (ein dokumentiertes Prädikat); Master, Member, Status und Ablauf werden clientseitig geprüft. `Invoke-Graph` ist die einzige Stelle mit `Invoke-MgGraphRequest` und wiederholt bei HTTP 429, bei der Fehlermeldung `Group <id> does not exist`, bei HTTP 404 auf Lesezugriffe der Ressourcen `governanceInvitations` und `governanceRequests` (Propagation) sowie kurzzeitig bei HTTP 403 auf `/tenantGovernance/` unmittelbar nach einer PIM-Aktivierung (Wartezeit auf die Verzeichnisreplikation; bei nicht lesbarem `wids`-Claim zusätzlich eine einmalige Sitzungserneuerung) höchstens siebenmal. Das bedeutet maximal **7 Versuche und 6 Wiederholungen** mit 4, 8, 16, 30, 30 und 30 Sekunden. Die Meldung `4/6` ist daher kein verkürzter Gesamtzähler, sondern die vierte Wiederholung von sechs; Diagnoseausgaben enthalten zusätzlich `Attempt=.../7`. Endet die Schleife früher, wird `GraphRetryStop` mit einem Grund wie `NotRetryable`, `SessionRenewalFailed`, `PostActivationPropagationWindowExpired` oder `MaximumAttemptsReached` geschrieben. `Retry-After` wird nicht ausgewertet.

### Fehlerbehandlung

| Situation | Verhalten |
| --- | --- |
| Anmeldung wird ausdrücklich abgebrochen | Das Skript meldet Benutzerabbruch, weist auf ein möglicherweise verdecktes WAM-/Browserfenster hin, verwirft den nicht verwendbaren Prozesskontext und behält den ursprünglichen SDK-Fehler. Ein solcher Fehler wird nicht als Beleg für fehlende Administratoreinwilligung ausgegeben. |
| Interaktive Anmeldung endet mit einem mehrdeutigen Fehler | `Connect-MgGraph` wird mit `ErrorAction = Stop` behandelt. Das Skript prüft in der Meldung zuerst Abbruch/verdeckt, MFA, Conditional Access und Broker. Nur falls der Dialog tatsächlich eine Freigabe verlangt, ist anschließend ausstehende oder abgelehnte Administratoreinwilligung zu prüfen; der ursprüngliche SDK-Fehler bleibt erhalten. |
| Rolle weder aktiv noch in PIM aktivierbar (`eligible`) | Sofortiger Abbruch (Master) bzw. `Failed` (Member) mit Angabe von Konto, Tenant und benötigter Rolle. |
| Erforderliche Administratoreinwilligung fehlt | Anmeldung oder Graph-Aufruf bricht ab (Master) bzw. meldet `Failed` (Member). Die Einwilligung muss vor dem Lauf durch eine hierfür berechtigte Administratorperson erteilt werden; das Skript erteilt oder erfindet sie nicht. |
| PIM-Richtlinie lehnt Aktivierung ab (`ExpirationRule`, `MfaRule`, `TicketingRule`, `PendingApproval`) | Abbruch bzw. `Failed` mit gezieltem Hinweis auf den auslösenden Parameter oder die ausstehende Freigabe. |
| HTTP 403 direkt nach PIM-Aktivierung | Das Skript prüft vorher den Claim `wids`. Fehlt die Rolle, weil das Token vor der Aktivierung ausgestellt wurde (nach einer Aktivierung durch das Skript immer), meldet es mit `-UseDeviceCode` einmalig per Gerätecode neu an; ohne den Schalter bricht es ab, denn über den Broker käme dasselbe Token zurück. Ist das Token in Ordnung, folgen bei einem 403 Wiederholungen mit Backoff nur für die Rollenreplikation; ist der Claim nicht lesbar, zusätzlich eine einmalige Tokenerneuerung. |
| HTTP 403 `Insufficient directory role`, Rolle laut PIM aktiv | Das Zugriffstoken enthält die Rolle nicht (ausgestellt vor der Aktivierung, vermutlich vom Windows-Anmeldebroker zwischengespeichert). Ist das nachweisbar, meldet das Skript mit `-UseDeviceCode` neu an, sonst bricht es vor dem ersten Aufruf ab und nennt Ausstellungs- und Ablaufzeit des Tokens, den Aktivierungszeitraum der Rolle und die Abhilfe; ist das Alter nicht nachweisbar, warnt es nur, und die 403-Meldung ergänzt die Diagnose. Wiederholungen mit demselben Token gibt es nicht. Abhilfe siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role). |
| Gerätecode-Anmeldung scheitert (`-UseDeviceCode`) | Die Meldung nennt den Gerätecode (Code rechtzeitig und vollständig eingeben), MFA, Administratoreinwilligung und Conditional Access, der den Gerätecode-Flow sperren kann, sowie den ursprünglichen SDK-Fehler. Sie verweist nicht auf ein verdecktes WAM-Fenster. Ein abweichendes Konto wird nur gewarnt. |
| HTTP 403 bleibt nach Wiederholungen bestehen | Die Meldung beginnt mit dem realen Graph-`error.code` und `error.message`; mögliche Ursachen folgen nur noch als Hinweise. Es ist keine automatische Diagnose für fehlende Administratoreinwilligung. Zu prüfen sind mindestens Token-Scopes/Consent, angemeldeter Tenant und Benutzer, aktive oder replizierte PIM-Zuweisung und Conditional Access. |
| Fenster geschlossen oder Prozess beendet | Member `Failed`; vorher wird `member-status.json` ein letztes Mal gelesen. |
| Zeitüberschreitung | Member `Failed`, Member-Terminal wird beendet, nächster Member. |
| Einladung im Master nicht sichtbar | Nach Backoff (2, 4, 8, 16, 30 s) `Failed` (Propagation-Timeout); es wird kein Request erzeugt. |
| Anmeldung im falschen Tenant (z. B. Master-Konto) | Member-Terminal bricht ab, Master meldet `Failed`. |
| Einstellung `canReceiveInvitations` aus | Abbruch mit Hinweis vor dem ersten Member-Terminal. |
| Bestehende gültige Einladung | Kein Fehler; sie wird wiederverwendet (`InvitationReused`). |

### Grenzen

- **Interne Parameter:** `-Phase`, `-RunDirectory` und `-RunId` werden vom Master-Terminal beim Start des Member-Terminals gesetzt und sind nicht für den manuellen Aufruf gedacht. Sie sind mit `DontShow` markiert und nicht in der Hilfe beschrieben. PowerShell blendet solche Parameter nur in der Tab-Vervollständigung aus; `Get-Help` und `Get-Command -Syntax` nennen sie trotzdem.
- **Dot-Sourcing:** Wird das Skript per `.` geladen (`. .\Invoke-GovernanceHandshake.ps1 -GoverningTenantFqdn <FQDN>`), stellt es nur seine Funktionen bereit und startet nichts. Das dient Tests und der Wartung.
- **PIM-Aktivierung:** Unterstützt direkte und gruppenbasierte Entra-Rollenberechtigungen (`GOV-PIE-*`, `unifiedRoleAssignmentScheduleRequest` mit `selfActivate`). Verlangt eine PIM-Richtlinie eine menschliche Genehmigung (`PendingApproval`) oder einen separaten Conditional-Access-Authentifizierungskontext beim Aktivieren, muss die Rolle vorab im Entra Admin Center aktiviert werden. Eine Deaktivierung beim Skriptende erfolgt nicht, da Entra PIM `selfDeactivate` in den ersten fünf Minuten nach der Aktivierung sperrt.
- **Aktueller Member-Prozess:** In Phase 1 wird die Member-Graph-Sitzung in `finally` getrennt; nur das sichtbare Fenster wartet anschließend auf Enter. Diese Pause erhält keinen Authentifizierungskontext.
- **Vorgesehene Phase 2:** Das Member-Terminal, die Graph-Sitzung und der per `RunId` angelegte Laufordner bleiben bestehen, bis der Request vom Master empfangen und angenommen wurde. Ob Broker, Conditional Access oder MFA eine zusätzliche Authentifizierung auslösen, muss live geprüft werden.
- Jede Anmeldung ist interaktiv; die Operatoren brauchen je Tenant ein Konto. Ist der Administrator eines Members eine andere Person, muss ihr das Member-Terminal übergeben werden.
- **`-UseDeviceCode`:** Die Gerätecode-Anmeldung kennt keinen Kontohinweis; das Konto wird im Browser gewählt (Abgleich nur mit Warnung). Der Code ist kurzlebig und kein Token; er erscheint im Fenster, wird nicht in die Logdatei geschrieben, kann aber im Member-Transkript (`-Diagnostic`) stehen. Conditional Access kann den Gerätecode-Flow sperren; dann bleibt nur der Weg ohne den Schalter.
- Die Master-Sitzung muss den ganzen Stapel überdauern. Bei vielen Membern `-RoleActivationDurationMinutes` im Rahmen der `ExpirationRule` erhöhen (z. B. `120`) oder den Lauf aufteilen.

### Abgleich der Beziehungen (für Phase 2 vorbereitet, nicht eingebunden)

Die Funktionen `Get-ReconciliationPlan`, `Compare-RelationshipWithTemplate`, `Get-PolicySignature` und `Compare-GovernanceVersion` sind implementiert und getestet, aber nicht in den Ablauf eingebunden.

- Beziehungen werden über `policySnapshot.policyId` dem Template zugeordnet, Templates ohne Beziehung gelten als `Missing`.
- Verglichen werden `policySnapshot.version` und die Version des Templates (`1`, `1.0` und `2` werden tolerant gelesen). Gleiche Version bedeutet aktuell, jede Abweichung `Stale`. Fehlt eine Version, entscheidet eine Signatur aus Gruppen, Rollen und Anwendungen. `policySnapshot.version` ist in Microsoft Learn nicht dokumentiert, steht aber in echten Antworten.
- Beziehungen ohne Template (`Orphans`) werden **nur gemeldet**, nie automatisch beendet. Eine Beziehung kann nicht gelöscht werden: Der Master kann nur `terminationRequestedByGoverningTenant` setzen, und erst der Member setzt `terminated`. Mit `terminated` werden laut Dokumentation die Ressourcen gelöscht, die bei der Erstellung der Beziehung im Member bereitgestellt wurden. Eine Terminierung braucht später einen eigenen Schalter (`-RequestTermination`) und `TenantGovernance-Relationship.ReadWrite.All`.
- Beziehungen mit `createdType = addOnTenant` oder dem Template `default` werden für den verwalteten Abgleichsbereich übersprungen. Das Überspringen darf nicht mit der Entscheidung gleichgesetzt werden, ob der Tenant bereits onboarded ist.

### Getestet und offen

**Offline geprüft** (93 Prüfungen, alle bestanden; Parser, vollständig gestubbte Anmeldung/PIM/Graph-Aufrufe sowie Ende-zu-Ende mit echtem Skripteinstieg und einem echten zweiten PowerShell-Prozess je Member): Onboarding, vorhandene Einladung, aktueller Reconciliation-Ablauf, expliziter Benutzerabbruch und mehrdeutiger Browserfehler, exakte Graph-Status/-Fehlerkörper, lokale JWT-Claim-Auswertung ohne Tokenwert, Token ohne Rolle nach eigener PIM-Aktivierung und bei bereits aktiver Rolle (Abbruch mit Anweisung in Master und Member, ohne erneute Anmeldung und ohne Tenant-Governance-Aufruf; Wartehinweis nur bei kurzer Restlaufzeit, "Abwarten hilft nicht" bei einem 24-Stunden-Token; sekundengenauer Vergleich von `iat` und Rollenbeginn; Anweisung bleibt von der 403-Umschreibung unberührt), nur Warnung samt Diagnose in der 403-Meldung, wenn das Alter des Tokens nicht nachweisbar ist, Gerätecode-Anmeldung `-UseDeviceCode` (Parameter und Kontohinweis, Anzeige des Gerätecodes statt Verwerfen, kein Gerätecode in der Logdatei, Kontoabweichung nur als Warnung, Fehlermeldung ohne WAM-Hinweis, einmalige erneute Anmeldung nach einer Aktivierung durch das Skript sowie bei einem älteren Token, Weitergabe an das Member-Terminal über `master-context.json`, Ende-zu-Ende mit je einer Erneuerung in Master und Member), nicht lesbarer Claim, PIM- und Modusdiagnose, `-Diagnostic` und `-Verbose`, retained Member-Transkript und Laufordner, automatische PIM-Rollenaktivierung (direkt und gruppenbasiert `GOV-PIE-*`, `RoleAssignmentExists`, `PendingApproval`, Richtlinienfehler, bei nicht lesbarem Claim Tokenerneuerung bei HTTP 403 nach der Aktivierung), fehlende Rollenberechtigung in Master und Member, ausgeschaltete Einstellung, Zeitüberschreitung samt Beenden des Prozesses, HTTP 403, falsche `runId`, falsches Konto, `-WhatIf`, Stapel, Propagation, Konfigurationsdatei und Quoting von Pfaden mit Leerzeichen. Die Testumgebung gehört nicht zum Repository. Diese Simulationen belegen den implementierten Kontrollfluss, aber keine vollständige Live-Freigabe-, Annahme- oder Beziehungslifecycle-Folge.

**Teilweise live beobachtet, Handshake noch nicht abgeschlossen:** Im Master wurde der Consent-Dialog ausgelöst und eine Administratoreinwilligung erteilt. Ein Konto mit Consent-Recht, aber ohne aktive oder aktivierbare Tenant-Governance-Rolle, wurde anschließend erwartungsgemäß abgelehnt. Bei einem zweiten Konto erschien kein Consent-Dialog mehr; die aktivierbare Rolle wurde per PIM auf `Provisioned` gesetzt. Der folgende Tenant-Governance-Aufruf ergab HTTP 403, worauf das Skript (in einer früheren Fassung) eine erneute interaktive Anmeldung einleitete. Diese wurde mit `User canceled authentication` beendet; dadurch gab es kein neues Token und der Member-Plan wurde als `Failed` ausgegeben. Das Verhalten wiederholte sich mit einer späteren Fassung, die bei fehlender Rolle im Token die Anmeldung einmalig erneuerte: Das zusätzliche Fenster wurde abgebrochen und beendete den gesamten Lauf. Die automatische Erneuerung wurde deshalb entfernt. Der vollständige Handshake ist weiterhin nicht live validiert.

**Weitere Live-Beobachtung (Master, Rolle bereits aktiv):** Ein erneuter Lauf innerhalb des Aktivierungszeitraums erkannte die Rolle als aktiv, PIM-Aufrufe und `GET /me` funktionierten. Der erste Tenant-Governance-Aufruf (`GET governanceRelationships` mit dem Master-Token und `governedTenantId` als Filter) lieferte `HTTP 403`, `error.code = forbidden`, `Insufficient directory role` und nannte als akzeptierte Rollen: Global Administrator, Global Reader, Security Reader, Security Operator, Security Administrator, Tenant Governance Administrator, Tenant Governance Reader, Tenant Governance Relationship Administrator und Tenant Governance Relationship Reader. Der Member war an diesem Schritt nicht beteiligt.

**Live-Beobachtung der Token-Claims (Master):** Das Skript las den Claim `wids` lokal. Die Rolle fehlte, obwohl PIM sie als aktiv meldete. Das Token war etwa 24 Stunden gültig und lag vor allen Aktivierungen dieses Tages; der Windows-Anmeldebroker hatte es über mehrere Läufe und drei Aktivierungen hinweg zurückgegeben. Damit ist ein vor der Aktivierung ausgestelltes, zwischengespeichertes Token als Ursache des HTTP 403 sehr wahrscheinlich (siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role)). Nach einer Aktivierung durch das Skript brach der nächste Lauf wie vorgesehen mit der Anweisung ab (Token 11:33 UTC, Rolle ab 15:29 UTC, Token weiterhin unverändert). Dass ein frisch ausgestelltes Token vom Dienst akzeptiert wird, wurde noch nicht gesehen (offener Punkt 4).

**Nicht live geprüft** (vor Phase 2 testen):

1. Ein Request ohne vorherige Einladung.
2. Was mit der alten Beziehung passiert, wenn ein aktualisiertes Template angenommen wird.
3. Vollständige Wiederanmeldung über den Windows-Anmeldebroker bei mehreren Konten, insbesondere wenn das erneute Fenster sichtbar in den Vordergrund gebracht werden muss.
4. Ein vollständiger Lauf mit `-UseDeviceCode`: Erwartet werden ein neues Token mit der Rolle in `wids`, erfolgreiche Tenant-Governance-Aufrufe im Master und, bei einer Aktivierung durch das Skript, die einmalige erneute Gerätecode-Anmeldung in Master und Member. Offen ist außerdem, ob Conditional Access den Gerätecode-Flow in den beteiligten Tenants zulässt. Beobachtet ist bisher nur der Fall mit dem alten Broker-Token.
5. Erfolgreiche Anmeldung und vollständiger Ablauf **nach erteilter** Administratoreinwilligung in Master und jedem Member-Tenant. Der Consent- und Aktivierungsablauf im Master sowie das Ausbleiben eines Tokens nach Benutzerabbruch wurden beobachtet; die darauf folgende erfolgreiche Wiederanmeldung ist offen.
6. Das Feld `policySnapshot.version`.
7. Die serverseitigen Filter auf `governedTenantId` sowie die Form der Antwort auf `POST governanceInvitations`.
8. Das Verhalten des sichtbaren Fensters (`Start-Process`, `-File`) in der verwendeten Konsole, etwa Windows Terminal.
9. Das Verhalten des Governance-Dienstes, wenn zwischen Master und Member bereits eine Beziehung mit `createdType = addOnTenant`, Template `default` oder einem nicht verwalteten Template besteht.
10. Ob ein Konto mit aktiver **Global Administrator**-Rolle die Tenant-Governance-Aufrufe ohne Tenant-Governance-Rollenzuweisung ausführen darf. Die aktuelle Implementierung akzeptiert im Rollencheck nur `Tenant Governance Administrator` und im Master zusätzlich `Tenant Governance Relationship Administrator`. Für den lesenden Aufruf `GET governanceRelationships` nennt der Dienst selbst in der 403-Antwort auch Global Administrator, Global Reader und weitere Rollen als zulässig (siehe Live-Beobachtung oben); für Schreibaufrufe wie das Senden einer Einladung oder die Annahme eines Requests ist das nicht belegt.
11. Ob Rollen aus einer Gruppenzuweisung (`GOV-PIE-*`) im Claim `wids` stehen und welchen Beginn die Rolleninstanz dann hat. Davon hängt ab, ob ein altes Token nachweisbar ist (Abbruch bzw. Gerätecode-Erneuerung) oder nur gewarnt wird. Zu prüfen mit `-Diagnostic` (`RoleClaimCheck`, `TokenClaims`, `PimInstance`). Belegt ist dagegen: `OutputType HttpResponseMessage` stellt im installierten SDK den Authorization-Header bereit, und der Windows-Anmeldebroker liefert das alte, etwa 24 Stunden gültige Token auch nach einer Aktivierung weiter.
12. Dass `Disconnect-MgGraph -SignOutFromBroker` im installierten SDK (2.41.1) kein Konto aus dem Broker entfernt. Die Aussage ist aus dem SDK-Quelltext und den installierten DLLs abgeleitet (`GetAccountsAsync` ohne `ListOperatingSystemAccounts` liefert eine leere Liste), aber nicht live bestätigt.

**Offene Entscheidungen für Phase 2:** Zuordnung der Gruppen `tenantGroupBank`, `tenantGroupInhouse` und `tenantGroupResource` zu den Template-Präfixen (`Bnk`, `Atr`, `Res`; das Haupt-README nennt `Rss`); Phase 1 liest alle Gruppen und braucht die Zuordnung nicht. Außerdem: ob ein geändertes Template die bestehende Beziehung aktualisiert oder eine neue anlegt (siehe Live-Test 2), ob der vorgezogene Consent für Phase-2-/PIM-Schreibberechtigungen in Member-Tenants akzeptiert wird und ob eine aktive Global-Administrator-Rolle nach erfolgreichem Live-Test als Fallback akzeptiert werden soll.

### Offene Code-Korrekturen

Diese Punkte sind bewusst noch nicht als umgesetzt dokumentiert. Die vorgeschlagenen, kleinen Änderungen betreffen das Skript und müssen vor Phase 2 separat geprüft werden:

1. In `member-status.json` den Wert `ready` ergänzen, im Reconciliation-Modus nach erfolgreicher Anmeldung und Rollenprüfung schreiben und im Master als erwarteten Endstatus anerkennen; Tests für `started`, `ready`, `failed` und Timeout ergänzen.
2. Die Prüfung in `Get-MemberPlan` trennen: Aktive Beziehungen bestimmen die Existenz und damit `onboarding`/`reconciliation`; `createdType` und Template für den Abgleichsumfang werden erst danach ausgewertet. Bestehende, aber nicht verwaltete aktive Beziehungen dürfen keine neue Einladung auslösen.
3. Vor Phase 2 einen verbindlichen Logging-Ansatz festlegen: entweder ein gemeinsamer prozessübergreifender Mutex mit dokumentiertem Fehlerverhalten oder getrennte Master-/Member-Logdateien.
4. Die automatische PIM-Aktivierung nur auf ausdrücklichen Wunsch ausführen (etwa über einen Schalter `-ActivateRole`) und sonst bei einer nur aktivierbaren Rolle mit einer Anweisung abbrechen. Ohne `-UseDeviceCode` lässt sich der Lauf nach einer Aktivierung durch das Skript unter Windows ohnehin nicht mit demselben Token fortsetzen.

### Evaluation: AzureApiEngine statt Zwei-Fenster-Betrieb

Vor Phase 2 ist zu entscheiden, ob die interne AzureApiEngine die Anmeldung mit `Connect-MgGraph` und den zweiten Prozess je Member ersetzt. Die Auswertung der Engine und des Skripts `Set-EntraDomainFederation` samt kombinierter Ablauflogik steht in [AzureApiEngine-Evaluation.md](./AzureApiEngine-Evaluation.md). [Test-GovernanceEngineFit.ps1](./Test-GovernanceEngineFit.ps1) liefert im Lab die fehlenden Messwerte: zwei Tokens in einem Prozess, Consent über den Standard-Scope, MFA-Claim `amr` und die Rolle im Token nach der Aktivierung. Es sendet keine Einladung und ändert nur mit `-Activate` etwas (PIM-Aktivierung). `Invoke-GovernanceHandshake.ps1` bleibt bis zur Entscheidung unverändert.

**Live-Gate am 19. November 2026 bestanden:** Je ein Master- und Member-Konto wurden über explizite Login-Hints angemeldet, beide Tokens enthielten die vorab erteilten Scopes und MFA, TGA war in beiden Tenants eligible, beide Aktivierungen wurden mit Status `Provisioned` angenommen, die jeweils zweite Anmeldung brachte die Rolle in `wids`, beide Tenant-Governance-Folgenaufrufe lieferten HTTP 200 und die parallele Zwei-Tenant-Prüfung ordnete beide Antworten korrekt zu. Das belegt die Engine-/Token-Architektur; Einladung, Request, Annahme und Terminierung sind damit weiterhin nicht live getestet.

Alle Installations-, Modul-, Variablen-, Smoke-Test- und Laufbefehle stehen gesammelt in [Run-GovernanceEngineFit.ps1](./Run-GovernanceEngineFit.ps1). Das Runbook unterstützt die Phasen `InstallPrerequisites`, `PrepareModule`, `SmokeTest`, `ReadOnly`, `ActivationWhatIf` und `Activate`. Die Reihenfolge ist:

```powershell
# Ab Repository-Root
powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
    .\governanceRelationships\Run-GovernanceEngineFit.ps1 `
    -Stage InstallPrerequisites

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 `
    -Stage PrepareModule

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 `
    -Stage SmokeTest

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 -Stage ReadOnly `
    -GoverningTenantFqdn '<governing>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -GoverningLoginHint '<governing-account>@<governing-domain>' `
    -GovernedLoginHint '<member-account>@<member-domain>' `
    -Diagnostic

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 -Stage ActivationWhatIf `
    -GoverningTenantFqdn '<governing>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -GoverningLoginHint '<governing-account>@<governing-domain>' `
    -GovernedLoginHint '<member-account>@<member-domain>' `
    -ActivationRole 'Tenant Governance Administrator'

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 -Stage Activate `
    -ApproveActivation `
    -GoverningTenantFqdn '<governing>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -GoverningLoginHint '<governing-account>@<governing-domain>' `
    -GovernedLoginHint '<member-account>@<member-domain>' `
    -ActivationRole 'Tenant Governance Administrator'
```

Sind Sie bereits im Ordner `governanceRelationships`, verwenden Sie `-File .\Run-GovernanceEngineFit.ps1` statt `.\governanceRelationships\Run-GovernanceEngineFit.ps1`. Jeder `pwsh.exe -File`-Aufruf startet bewusst einen neuen Prozess; das ist nach einem Modul-Rebuild erforderlich, damit .NET keine alte `AzureApiEngine.dll` weiterverwendet.

`-Stage Activate` ist die einzige Phase, die den PIM-Zustand ändert und verlangt zusätzlich `-ApproveActivation`. Tenant-Platzhalter werden vor einem Sign-in abgewiesen. Mit `-GoverningLoginHint` und `-GovernedLoginHint` wird das gewünschte Konto vor der Anmeldung protokolliert und der interaktive MSAL-Flow eingeschränkt. Nach dem Sign-in muss das tatsächlich ausgewählte Konto mit dem Hinweis übereinstimmen; andernfalls endet der Tenant-Preflight mit `account-selection = fail`. Bei bereits installiertem Engine-Modul kann `-EngineModulePath '<pfad>\AzureApiEngine.psd1'` übergeben werden; sonst baut das Runbook die mitgelieferte Quelle in `%LOCALAPPDATA%\AzureApiEngine-Lab\1.0.0`.

Nach einem Quell-Update das Runbook mit `pwsh.exe -NoProfile -File ...` in einem neuen Prozess starten. .NET kann eine bereits geladene DLL nicht aus einem laufenden PowerShell-Prozess entladen. Das Runbook bricht deshalb gezielt ab, wenn es einen anderen `AzureApiEngine.dll`-Pfad im Prozess erkennt, anstatt den alten Code mit neuer Konfiguration auszuführen. `-Stage PrepareModule` baut aktuell immer neu, erstellt bei einem gesperrten Altmodul ein frisches, zeitgestempeltes Modulverzeichnis und merkt sich den aktuellen Pfad.

Der erste Live-`ActivationWhatIf` zeigte zunächst drei fehlende delegierte Berechtigungen im Member-Tenant. Nach der zentralen Erteilung bestanden der erneute `ReadOnly`-Lauf und der anschließende `Activate`-Lauf vollständig. Die fehlenden Berechtigungen waren `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory` und `User.Read` für **Microsoft Graph Command Line Tools** (`14d82eec-204b-4c2f-b7e8-296a70dab67e`).

`Test-GovernanceEngineFit.ps1` prüft inzwischen alle Tenants vollständig, bevor überhaupt ein PIM-Schreibzugriff erlaubt wird. Fehlt bei einem Tenant Consent, die Rolle oder ein MFA-Claim für eine noch notwendige Aktivierung, bleibt die Phase für **alle** Tenants bei `activation-gate = skipped/fail`. Abhängige `pim-state`-/`role-in-token`-/`governance-api`-Prüfungen werden als `skipped` statt als weitere primäre Fehler ausgegeben; der Paralleltest läuft nur mit Tenants, deren `/me`-Prerequisite erfolgreich war.

Die Offline-Sicherheitsfälle werden mit Pester ausgeführt:

```powershell
Invoke-Pester .\governanceRelationships\Test-GovernanceEngineFit.Tests.ps1 -Output Detailed
```
