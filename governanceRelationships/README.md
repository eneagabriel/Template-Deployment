# Governance Relationships

## Automatisierter Governance-Handshake (Phase 1)

Das Skript `Invoke-GovernanceHandshake.ps1` automatisiert den ersten Schritt des Handshakes zwischen dem **Master** (Governing Tenant) und einem **Member** (Governed Tenant). Alle Begriffe und Aufrufe stehen in der Hilfe des Skripts (`Get-Help .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -Full`).

```text
1. Member  -> Master   Governance-Einladung senden            (Phase 1, implementiert und offline geprüft)
2. Master  -> Member   Governance Request mit Template senden  (Phase 2, nicht umgesetzt)
3. Member              Request annehmen, Beziehung besteht     (Phase 2, nicht umgesetzt)
```

**Stand:** Phase 1 ist implementiert und offline geprüft. Live ausgeführt wurde sie mit einem Master und einem Member: Onboarding mit PIM-Aktivierung und zweiter Anmeldung je Tenant, danach ein Lauf mit bereits aktiven Rollen und wiederverwendeter Einladung sowie ein Lauf in einem frischen `pwsh`-Prozess (Exitcode 0). Nicht Teil dieser Läufe waren der Modus `reconciliation`, mehrere Member, `-ConfigurationPath`, `-WhatIf` und der Rückfall auf Global Administrator. Phase 1 endet vor dem Erzeugen des Governance Requests; Request, Annahme, Abgleich der Beziehungen und Terminierung fehlen. Die Konfiguration `governanceRelationships\<Master>\governanceRelationships.json` wird nur gelesen (Liste der Member). Beziehungs-IDs werden nicht dauerhaft gespeichert, sondern bei Bedarf aus Microsoft Graph ermittelt; ob sie sich bei einer Aktualisierung ändern, ist noch nicht live verifiziert. Der Zustand liegt in Microsoft Graph.

### Anleitung: Handshake starten

Diese Anleitung zeigt, welche Befehle eine Kollegin oder ein Kollege wo, in welcher Reihenfolge und in welchen Fällen ausführt. Das Skript ist der einzige Einstieg: ein Skript, ein Terminal, eine Engine. Es gibt kein zweites Fenster und keine Statusdateien; Tokens bleiben im Arbeitsspeicher. Die Cmdlets der AzureApiEngine (`Connect-AzureApiEngine`, `Invoke-AzureApiRequest` und weitere) ruft das Skript selbst auf; sie werden nicht von Hand ausgeführt.

> **Hinweis zum Stand dieser README:** Dieser Abschnitt beschreibt den aktuellen Ablauf. Große Teile der Abschnitte ab [Voraussetzungen](#voraussetzungen) stammen noch vom früheren Ablauf mit `Connect-MgGraph` und einem zweiten Fenster je Member (u. a. PowerShell 7.2, `Microsoft.Graph.Authentication`, `-UseDeviceCode`, `-Diagnostic`, Member-Terminal, JSON-Laufzustand, `FreshTokenRequired`) und werden überarbeitet. Bei Abweichungen gelten dieser Abschnitt und `Get-Help .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -Full`.

#### Wo und womit

| Anforderung | Warum |
| --- | --- |
| `pwsh` (PowerShell 7.6 oder neuer), **nicht** `powershell.exe`. Im Windows Terminal das Profil „PowerShell“ wählen, nicht „Windows PowerShell“. | Die AzureApiEngine ist für .NET 10 gebaut. Windows PowerShell 5.1 ist unter Windows die Standard-Shell; sie lehnt das Skript sofort mit `ScriptRequiresUnmatchedPSVersion` ab (`#requires`-Anweisung für PowerShell 7.6) und führt nichts aus. Version prüfen: `$PSVersionTable.PSVersion`. |
| Ein Arbeitsplatz mit Browser | Jede Anmeldung öffnet den Systembrowser des Rechners, auf dem das Skript läuft. Eine unbeaufsichtigte Ausführung gibt es nicht. |
| Der Repository-Root als aktueller Ordner | Die Beispiele verwenden `.\governanceRelationships\...`. Relative Pfade für `-ConfigurationPath` und `-LogPath` gelten ab dem aktuellen Ordner, der Standardordner des Moduls ab dem Skript. |
| Je Tenant (Master und jeder Member) ein Konto mit **Tenant Governance Administrator** oder **Global Administrator**, aktiv oder in PIM berechtigt (`eligible`) | Das Skript wählt die Rolle in fester Reihenfolge selbst (zuerst Tenant Governance Administrator, aktiv vor berechtigt; dann Global Administrator, ebenfalls aktiv vor berechtigt) und aktiviert sie bei Bedarf über PIM. Global Administrator ist nur der Rückfall und wird mit einer Warnung protokolliert. |

#### Einmal vorbereiten

1. **Modul bereitstellen.** Das gebaute Modul der AzureApiEngine stellt Lennart bereit; das Skript baut und lädt nichts herunter. Der Ordner muss `AzureApiEngine.psd1`, `AzureApiEngine.dll`, `Microsoft.Identity.Client.dll` und `Microsoft.IdentityModel.Abstractions.dll` enthalten. Er liegt standardmäßig als `governanceRelationships\AzureApiEngine` neben dem Skript (anderer Ort: `-EngineModulePath`) und gehört **nicht** ins Repository.
2. **Dateien freigeben.** Heruntergeladene Dateien vorher von der Internetmarkierung befreien:

   ```powershell
   Get-ChildItem .\governanceRelationships\AzureApiEngine -Recurse -File | Unblock-File
   ```

3. **Tenants prüfen.** Das Skript ändert davon nichts. Die Administratoreinwilligung hat Atruvia je Tenant vorab erteilt; fehlt ein Scope, stoppt das Skript mit Tenant, Konto und Scope. Im Master müssen Einladungen aktiviert sein (`canReceiveInvitations = true`, Standard: aus; nötig für Member im Modus `onboarding`).

#### Befehle eines Laufs

1. **Terminal öffnen, Version prüfen, in den Repository-Root wechseln.** Immer; in `pwsh`, nicht in `powershell.exe`.

   ```powershell
   $PSVersionTable.PSVersion        # 7.6 oder neuer
   Set-Location '<Pfad zum Repository>'
   ```

2. **Hilfe lesen.** Beim ersten Mal. Die Hilfe ist die maßgebliche Beschreibung von Parametern, Rollenreihenfolge, Anmeldungen und Grenzen.

   ```powershell
   Get-Help .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -Full
   ```

3. **Parameter festlegen.** Ein Satz Parameter für Vorschau und Lauf, damit der Lauf mit genau den Werten der Vorschau startet. Tenants als FQDN oder Tenant-GUID.

   ```powershell
   $params = @{
       GoverningTenantFqdn = 'master001.onmicrosoft.com'
       GovernedTenantFqdn  = 'member001.onmicrosoft.com'
   }
   ```

4. **Vorschau.** Empfohlen vor dem ersten Lauf und vor jedem größeren Stapel. Es erfolgen nur Anmeldungen und lesende Aufrufe: keine Rollenaktivierung, keine Einladung. `Planned` heißt: Hier würde das Skript schreiben. Eine nur berechtigte (`eligible`) Rolle bleibt unaktiviert; ist das die Master-Rolle, sind alle Member `Planned`, ohne Aussage zum Modus, und kein Member wird angemeldet. Für eine aussagekräftige Vorschau die Rolle vorher im Entra Admin Center aktivieren.

   ```powershell
   .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf
   ```

5. **Lauf.** Das Skript meldet zuerst am Master an, danach nacheinander an jedem Member (siehe [Anmeldungen im Lauf](#anmeldungen-im-lauf)). `$results` behält die Ergebnisobjekte; die Fortschrittsmeldungen erscheinen trotzdem in der Konsole.

   ```powershell
   $results = .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
   ```

6. **Ergebnis prüfen.** Die Standardansicht zeigt nur Member, Status, InvitationId und Duration; die Meldung eines fehlgeschlagenen Members steht in `Message`.

   ```powershell
   $results | Format-Table Member, Status, Mode, RoleUsed, RoleActivated, InvitationId, Duration
   $results | Where-Object Status -eq 'Failed' | Format-List Member, Message
   ```

**Alternative zu 5 und 6: frischer Prozess mit Exitcode.** Wenn der Exitcode gebraucht wird und nach einem Austausch des Moduls (.NET gibt eine geladene `AzureApiEngine.dll` erst mit dem Prozess frei):

```powershell
pwsh -NoProfile -File .\governanceRelationships\Invoke-GovernanceHandshake.ps1 -GoverningTenantFqdn 'master001.onmicrosoft.com' -GovernedTenantFqdn 'member001.onmicrosoft.com'
$LASTEXITCODE                      # 0: kein Member Failed; 1: mindestens ein Member Failed oder Fehler im Master
```

In einer laufenden Sitzung ist `$LASTEXITCODE` nach einem normalen Ende nicht verlässlich (es behält den Wert eines früheren Befehls); dort entscheidet `Status` in `$results`.

#### Fälle und Varianten

Jede Zeile ergänzt oder ersetzt Einträge in `$params` (Schritt 3):

| Fall | Ergänzung | Warum |
| --- | --- | --- |
| Mehrere Member | `GovernedTenantFqdn = 'member001.onmicrosoft.com', 'member002.onmicrosoft.com'` | Master-Anmeldung und Master-Rolle gelten für den ganzen Lauf; je Member folgt eine eigene Anmeldung. Höchstens 20 Member je Lauf; mehr auf mehrere Läufe aufteilen. |
| Alle Member der Konfiguration | `ConfigurationPath = '.\governanceRelationships\<Master>\governanceRelationships.json'` statt `GovernedTenantFqdn` | Die Member sind alle `tenantPrimaryDomain`-Einträge der Gruppen `tenantGroup*` (ohne Doppelte). `governanceTenantPrimaryDomain` in der Datei muss zu `GoverningTenantFqdn` passen. Zuerst mit `-WhatIf`. |
| Einzelne Member der Konfiguration | `ConfigurationPath` zusammen mit `GovernedTenantFqdn` | `GovernedTenantFqdn` wählt dann aus der Konfiguration aus; die Member müssen dort stehen. Praktisch, um nur fehlgeschlagene Member zu wiederholen. |
| Protokolldatei | `LogPath = "$env:USERPROFILE\Documents\handshake.log"` | Nachweis und Fehlersuche. Das Verzeichnis muss existieren; die Datei wird fortgeschrieben (UTC) und enthält Tenant-FQDNs, Tenant-IDs, Einladungs-IDs, Konten und gegebenenfalls Ticketangaben, nie Tokens. Auch unter `-WhatIf` wird geschrieben. |
| PIM verlangt Angaben | `RoleActivationJustification`, `RoleActivationTicketNumber`, `RoleActivationTicketSystem` | Nur nötig, wenn die PIM-Richtlinie eines Tenants Begründung oder Ticket verlangt; die Fehlermeldung nennt die Regel. Wirkt nur, wenn das Skript eine Rolle aktiviert. |
| Rolle länger aktiv | `RoleActivationDurationMinutes = 120` (30 bis 1440, Standard 60) | Bei vielen Membern, damit Rolle und Token den ganzen Lauf überdauern. Die Dauer muss die `ExpirationRule` des Tenants erlauben. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben. |
| Modul an anderer Stelle | `EngineModulePath = 'C:\Tools\AzureApiEngine'` (Ordner oder `.psd1`) | Wenn der Modulordner nicht neben dem Skript liegt. |
| Längere Wartezeit | `TimeoutMinutes = 20` (1 bis 240, Standard 10) | Wartezeit je Wartevorgang, etwa bis die Einladung im Master sichtbar ist. Der Wert verlängert keine Token und wird nicht durch deren Restlaufzeit begrenzt. |

#### Anmeldungen im Lauf

Das Skript gibt kein Konto vor. Im Browser das Konto des jeweils genannten Tenants wählen und die Anmeldung vollständig abschließen (MFA); das Fenster kann hinter anderen Fenstern liegen. Danach zeigt die Konsole `Signed in as <Konto> in <Tenant-ID>`. Ein falscher Tenant stoppt diesen Tenant vor dem ersten Graph-Aufruf (Master: Abbruch des Laufs, Member: `Failed`).

Die Reihenfolge ist: Master, dann Member 1, Member 2 und so weiter. Je Tenant gilt:

| Ausgangslage | Anmeldungen | Ablauf |
| --- | --- | --- |
| Die Rolle ist schon aktiv und im Token | 1 | Anmelden, die Rolle wird verwendet. |
| Die Rolle ist nur berechtigt (`eligible`) | 2 | Anmelden, das Skript aktiviert die Rolle über PIM, danach **noch einmal mit demselben Konto** anmelden, weil das Token die Rolle erst dann im Claim `wids` enthält. |

Beispiel: Ein Master und ein Member, beide nur berechtigt: 4 Anmeldungen. Wer die Rolle vorher im Entra Admin Center aktiviert, braucht in der Regel je Tenant nur eine. Ein anderes Konto, ein anderer Tenant oder eine auch danach fehlende Rolle stoppt den Tenant (`Failed`).

#### Ergebnis lesen

| Status | Bedeutung | Nächster Schritt |
| --- | --- | --- |
| `Invited` | Die Einladung des Members ist im Master bestätigt. `InvitationReused` zeigt, ob eine vorhandene gültige Einladung wiederverwendet wurde. | Phase 2 (Request des Masters, Annahme durch den Member) ist nicht umgesetzt; der Handshake ist damit noch nicht abgeschlossen. |
| `Ready` | Modus `reconciliation`: Zwischen Master und Member besteht schon eine aktive Beziehung. Anmeldung und Rolle sind bestätigt, eine Einladung ist nicht nötig. | Keiner. |
| `Planned` | Nur mit `-WhatIf`: Hier würde das Skript schreiben (Rolle aktivieren oder Einladung senden). | Lauf ohne `-WhatIf`. |
| `Failed` | Fehler bei genau diesem Member; die übrigen Member laufen weiter. Die Meldung steht in der Konsole (`Fehlgeschlagen: …`) und in `Message`. | Ursache beheben und den Member erneut starten. |

Der Modus (`Mode`) ergibt sich aus dem Master: Besteht mindestens eine aktive Beziehung zum Member, ist es `reconciliation`, sonst `onboarding`. Ein Fehler beim Master (Tenant-ID, Anmeldung, Rolle, Einladungseinstellung) beendet den Lauf mit einer Fehlermeldung, bevor ein Member bearbeitet wird.

#### Erneut starten

Ein erneuter Lauf ist gefahrlos, auch nach einem Abbruch (Strg+C, geschlossenes Browserfenster): Es bleibt kein lokaler Zustand zurück. Eine gültige Einladung wird wiederverwendet, eine aktive Rolle verwendet, ein Member mit aktiver Beziehung ist `Ready`. Fehlgeschlagene Member lassen sich allein wiederholen, indem `GovernedTenantFqdn` nur diese Member nennt.

#### Häufige Meldungen

| Meldung (Auszug) | Ursache | Maßnahme |
| --- | --- | --- |
| `ScriptRequiresUnmatchedPSVersion`, „… #requires-Anweisung für Windows PowerShell 7.6 …“ | In `powershell.exe` (Windows PowerShell 5.1) gestartet. | `pwsh` starten. |
| „Der Pfad … des Engine-Moduls existiert nicht“ oder Hinweis auf eine fehlende Datei | Der Modulordner fehlt oder ist unvollständig. | Modulordner von Lennart nach `governanceRelationships\AzureApiEngine` legen oder `-EngineModulePath` angeben; `Unblock-File` ausführen. Die Meldung nennt die benötigten Dateien. |
| „Das Konto … besitzt … weder eine aktive noch eine in PIM aktivierbare Zuweisung …“ | Das im Browser gewählte Konto hat in diesem Tenant keine der beiden Rollen. | Im Browser das richtige Konto wählen oder die Rolle zuweisen lassen. |
| „Das gehaltene Token … enthält die Rolle … nicht (Claim wids). Zweite Anmeldung …“ | Erwartet nach einer Aktivierung durch das Skript. | Im Browser mit **demselben** Konto erneut anmelden. Endet der Tenant danach als `Failed`, den Lauf wiederholen: Die Rolle ist dann schon aktiv. |
| PIM-Aktivierung abgelehnt (`ExpirationRule`, `MfaRule`, `TicketingRule`, `JustificationRule`) oder „… erfordert eine Genehmigung …“ | Die PIM-Richtlinie des Tenants stellt Bedingungen. | `ExpirationRule`: `-RoleActivationDurationMinutes` verringern. `TicketingRule` und `JustificationRule`: Ticket beziehungsweise Begründung per Parameter angeben (siehe Fälle). `MfaRule` oder Authentifizierungskontext: im Browser mit MFA anmelden oder die Rolle vorher im Entra Admin Center aktivieren. Genehmigungspflicht: die Freigabe abwarten. Danach erneut starten. |
| „Im Master sind Einladungen deaktiviert (canReceiveInvitations = false) …“ | Die Einstellung im Master ist aus (Standard). | Im Master aktivieren; das Skript ändert sie nicht. Dann erneut starten. |
| „Die Restlaufzeit für den Master/Member … beträgt nur N Minuten …“ | Token oder Rolle laufen in weniger als 15 Minuten ab; Tokens werden nicht erneuert. | Neuen Lauf starten, bei Bedarf mit längerer `-RoleActivationDurationMinutes`. Betrifft es das Master-Token, sind alle noch offenen Member betroffen. |
| „Der Schutzschalter (Circuit Breaker) der AzureApiEngine … geöffnet …“ | Mehrere HTTP-Fehler hintereinander in diesem Tenant. | Ursache der vorangegangenen Fehler beheben (meist Rolle oder Berechtigung) und den Member neu starten. Es gibt keine automatische Wiederholung. |

#### Grenzen im Betrieb

- Phase 2 (Request, Annahme, Abgleich, Terminierung) ist nicht umgesetzt; `Invited` ist daher nicht das Ende des Handshakes.
- Höchstens 20 Member je Lauf; mehr stoppt vor jeder Anmeldung mit der Aufforderung, auf mehrere Läufe aufzuteilen.
- Wiederholt werden nur HTTP 429, „Group … does not exist“, HTTP 404 beim Lesen von Einladungen und Requests (Propagation) und einmalig HTTP 403 nach einer Rollenaktivierung (Wartezeit 4, 8, 16, danach 30 Sekunden; höchstens 7 Versuche). **HTTP 502, 503 und 504 werden nicht wiederholt**, `Retry-After` wird nicht ausgewertet. Der betroffene Member ist `Failed` und wird in einem neuen Lauf wiederholt.
- Eine aktivierte Rolle wird am Ende nicht deaktiviert; sie läuft nach der gewählten Dauer von selbst ab.
- Es wird nichts auf die Festplatte geschrieben, außer der optionalen Logdatei (`-LogPath`).

### Voraussetzungen

- PowerShell 7.2 oder neuer und das Modul `Microsoft.Graph.Authentication`.
- Die einmalige Administratoreinwilligung aus dem folgenden Abschnitt muss je Tenant bereits erteilt sein.
- Aktive oder in PIM aktivierbare (`eligible`) Rolle **Tenant Governance Administrator** im Master und im jeweiligen Member (direkt oder über eine rollenzuweisbare Gruppe wie `GOV-PIE-*`). Ist die Rolle beim Anmelden noch nicht aktiv, aktiviert das Skript sie automatisch über PIM (`selfActivate`). Im Master wird ersatzweise auch **Tenant Governance Relationship Administrator** akzeptiert. Fehlt sowohl eine aktive als auch eine aktivierbare Zuweisung, bricht das Skript mit einem Fehler ab. Zuverlässiger ist es, die Rolle im Entra Admin Center zu aktivieren, **bevor** das Skript die erste Anmeldung durchführt: Ein Token enthält nur Rollen, die bei seiner Ausstellung aktiv waren (siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role)). Auch das hilft nur, solange der Windows-Anmeldebroker kein älteres Token zwischengespeichert hat; mit `-UseDeviceCode` entfällt diese Einschränkung.
- Im Master sind Einladungen aktiviert (`canReceiveInvitations = true`; Standard: aus). Das Skript liest die Einstellung nur und bricht ab, wenn sie aus ist.
- Je Tenant ein Konto mit interaktiver Anmeldung (mit MFA, sofern die PIM-Richtlinie bei der Aktivierung MFA verlangt). Zur tatsächlichen Anzahl der Anmeldungen siehe den folgenden Hinweis.

### Kontowahl und Anmeldungskontrollen

Das Skript übergibt keinen Login-Hint und erzwingt kein bestimmtes Konto im Browser oder Windows-Broker. Die
bedienende Person wählt das Konto im Anmeldefenster. Nach jeder Anmeldung prüft das Skript **lokal und vor jedem
Graph-Aufruf**, dass:

1. die `tid` des Tokens exakt dem aufgelösten Tenant der Seite entspricht;
2. die Anmeldeart delegiert ist;
3. alle für diese Seite erforderlichen Scopes vorhanden sind.

Anschließend erscheint `Signed in as <account> in <tenant>`. Bei einer abweichenden Tenant-ID stoppt der Lauf mit
einem Hinweis auf erwarteten und tatsächlichen Tenant sowie einer Aufforderung, erneut anzumelden. Master und Member
dürfen nicht auf dieselbe Tenant-ID aufgelöst werden; ein Member-Token aus dem Master-Tenant wird abgelehnt.
Nach einer Aktivierung darf eine erforderliche Neuanmeldung nur dasselbe Konto (`UPN`) verwenden wie die erste
Anmeldung. Ein Konto im richtigen Tenant, aber ohne die erforderliche Rolle, wird anschließend durch den
Rollencheck gestoppt.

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

`N + 1` Anmeldungen gelten nur, wenn die Rollen **vor der ersten Tokenausstellung aktiv** sind und das erste Token
die Rolle enthält: eine Anmeldung im Master plus eine je Member.

Ist das erste Token älter als der Beginn der aktiven Rolle — unabhängig davon, ob dieses Skript, ein früherer Lauf oder
das Portal die Rolle aktiviert hat — beendet das Skript die Sitzung, versucht genau eine interaktive Browser-Anmeldung
mit temporär deaktiviertem WAM und verlangt dabei dasselbe Konto wie bei der ersten Anmeldung. Der ursprüngliche
WAM-Optionswert wird in `finally` wiederhergestellt. Enthält das neue Token die Rolle, läuft der Vorgang weiter; sonst
endet dieser Tenant mit `fresh-token-required`. Je Tenant mit einem vor Rollenbeginn ausgestellten Token ist deshalb
**eine zweite brokerfreie Anmeldung** einzuplanen.

Mit explizitem `-UseDeviceCode` wird die zweite Anmeldung ebenfalls, aber ausdrücklich, per Gerätecode ausgeführt.
Gerätecode ist kein Standard und kann durch Conditional Access blockiert sein. Ein falscher Tenant oder eine Auswahl
des anderen Kontos kann eine manuelle Wiederholung kosten; die Tenant-, Scope- und Konto-Prüfung stoppt vor dem
nächsten Graph-Aufruf. Eine einfache Wiederholung desselben Laufs ist **keine Token-Erneuerung**.

Der Anmeldedialog (WAM-Fenster, Browser oder Gerätecode-Seite) kann hinter anderen Fenstern liegen. Er muss in den
Vordergrund geholt und vollständig abgeschlossen werden; bei Abbruch endet der Vorgang.

### Rolle aktiv, aber HTTP 403 (`Insufficient directory role`)

Zeigt PIM die Rolle als aktiv, der Tenant-Governance-Dienst lehnt den Aufruf aber mit `HTTP 403`, `error.code = forbidden` und `Insufficient directory role. One of the following roles is required: ...` ab, enthält das Zugriffstoken die Rolle nicht. Rollen stehen im Claim `wids` und werden nur bei der Ausstellung eines Tokens übernommen. Die PIM-Aufrufe des Skripts (aktive und aktivierbare Rollen, `selfActivate`) funktionieren trotzdem, weil sie den aktuellen PIM-Zustand lesen; daher meldet das Skript die Rolle als aktiv und scheitert erst beim ersten Tenant-Governance-Aufruf.

Der Windows-Broker (WAM) kann bei einer erneuten Anmeldung das zwischengespeicherte, bis etwa 24 Stunden gültige
Token zurückliefern. `Disconnect-MgGraph` leert den Broker nicht.

In SDK 2.41.1 lautet der **tatsächlich gebundene** Parameter `-DisableLoginByWAM`; der Parametertag in
`Get-Help -Parameter *` zeigt wegen einer Dokumentationsabweichung dagegen `-EnableLoginByWAM`. Die installierte
Hilfe dokumentiert Persistenz über PowerShell-Sitzungen, und ein frischer Prozess sah den gespeicherten Wert. Das
Skript ermittelt den Parameter deshalb dynamisch, legt die ursprüngliche Einstellung ab und stellt sie wieder her.
Es wertet den Wert nicht als Erfolgsbeweis aus. Ob WAM bei der Standard-Client-ID wirklich umgangen wurde, wird erst
über ein neueres Token und den enthaltenen `wids`-Claim entschieden; das ist weiterhin live zu prüfen.

**Live beobachtet (Lab, SDK 2.41.1):** Zwei aufeinanderfolgende Läufe erhielten dasselbe Token, ausgestellt um
14:26 UTC und gültig bis 14:31 UTC am Folgetag. Die Rolle wurde um 14:31 UTC aktiv. Ein einfacher erneuter Start
lieferte dasselbe alte Token; WAM hatte die Rolle nicht in `wids` nachgeladen. Ein früheres Lab zeigte dasselbe Muster
über mehrere Läufe hinweg. Der Stale-Token-Guard stoppte jeweils vor dem ersten Tenant-Governance-Aufruf.

**`Disconnect-MgGraph -SignOutFromBroker` ist keine verlässliche Abhilfe** (aus Quelltext und installierten DLLs abgeleitet, nicht live bestätigt): Der SDK (2.41.1) fragt zum Entfernen der Konten `GetAccountsAsync()` eines MSAL-Clients mit Standard-`BrokerOptions` ab. Der Windows-Broker von MSAL (4.90) liefert Konten nur, wenn `ListOperatingSystemAccounts` aktiviert ist; sonst gibt er sofort eine leere Liste zurück (Protokollzeile „ListWindowsWorkAndSchoolAccounts option was not enabled“). `Microsoft.Graph.Authentication.Core.dll` setzt diese Option nicht. Es wird dann kein Konto entfernt, und der Befehl bleibt folgenlos. Das Skript empfiehlt ihn deshalb nicht mehr und führt ihn nie aus.

Verhalten des Skripts:

- Vor jedem `Connect-MgGraph` protokolliert das Skript den aktuellen Wert von `DisableLoginByWAM` aus
  `Get-MgGraphOption`; nach bestandener Kontextprüfung protokolliert es `ContextScope`, `AuthType`,
  `TokenCredentialType` und den Ausstellungszeitpunkt (`TokenIssued`).
- Nach der Rollenprüfung (bereits aktiv oder frisch aktiviert) liest das Skript den Claim `wids` lokal und vergleicht den Ausstellungszeitpunkt `iat` des Tokens sekundengenau mit dem Beginn der Rolleninstanz. Dafür genügt ein zusätzlicher `GET /me`; der Tokenwert wird nie ausgegeben oder gespeichert.
- Enthält das Token die Rolle, geht der Lauf normal weiter.
- Fehlt die Rolle und wurde das Token **nachweislich vor der Rolle ausgestellt** (nach einer Aktivierung durch das Skript immer; bei bereits aktiver Rolle, wenn `iat` vor dem Beginn der Rolle liegt):
  - Unabhängig davon, wer die Rolle aktiviert hat (dieser Lauf, ein früherer Lauf oder das Portal), wird genau ein
    Browser-Neuanlauf mit temporär deaktiviertem WAM versucht. Die Neuanmeldung muss dasselbe Konto verwenden. Die
    WAM-Option wird danach in `finally` immer wiederhergestellt.
    - Enthält das neue Token die Rolle, geht der Lauf weiter.
    - Ist das Token weiterhin zu alt, stoppt der Tenant ohne Tenant-Governance-Aufruf mit
      `fresh-token-required`. Ein Member übermittelt diesen Wert über `member-status.json`; der Master meldet
      `FreshTokenRequired` und fährt mit dem nächsten Member fort.
  - Mit explizitem `-UseDeviceCode` ist die zweite Anmeldung der Gerätecode-Flow statt des WAM-Aus-Versuchs.
    Er liefert erwartungsgemäß ein neues Token, bleibt aber ein Live-CA-Test.
- Fehlt die Rolle, ohne dass das Token nachweislich älter ist (etwa bei einer Zuweisung über eine Gruppe, deren Beginn nicht dem Zeitpunkt der Aktivierung entspricht), gibt das Skript nur eine Warnung aus und läuft weiter. Die Antwort des Dienstes entscheidet; eine spätere 403-Meldung beginnt mit dem echten `error.code` und `error.message` und ergänzt die Diagnose.
- Ist der Claim mit dem installierten SDK nicht lesbar, bleibt es beim früheren Verhalten: einmalige Tokenerneuerung und Wiederholungen mit Backoff bei einem 403 direkt nach einer Aktivierung.
- Die Prüfung ist lokal; maßgeblich bleibt die Antwort des Dienstes.

Abhilfe, falls `fresh-token-required` ausgegeben wird:

1. Eine Rolle im Entra Admin Center **vor dem ersten Sign-in** aktivieren. Das hilft nur, wenn der Broker noch kein
   vor der Aktivierung ausgestelltes Token zwischengespeichert hat.
2. Nur in einem freigegebenen Lab und wenn Conditional Access es zulässt, explizit mit Gerätecode arbeiten:

   ```powershell
   .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -UseDeviceCode
   ```

   Die Anmeldung läuft im Master und in jedem Member-Fenster per Gerätecode. **Grenze:** Conditional Access kann den
   Gerätecode-Flow sperren.
3. Der Entscheidung von Lennart folgen: genehmigte Engine-Ausnahme oder eigene Client-ID mit wirksam nachgewiesenem
   brokerfreiem Flow.

Nicht als Abhilfe behandeln: einfaches erneutes Starten, solange WAM dasselbe alte Token zurückliefert.

**Test von Null im Lab:** Die Enterprise-Anwendung mit der Anwendungs-ID `14d82eec-204b-4c2f-b7e8-296a70dab67e` im Entra Admin Center unter Enterprise-Anwendungen über die Anwendungs-ID suchen und die Administratoreinwilligung widerrufen oder die Enterprise-Anwendung auf der Seite Eigenschaften löschen; offene Anfragen unter Administratoreinwilligungsanforderungen löschen. Ein Widerruf macht bereits ausgestellte Tokens nicht ungültig, und ein im Windows-Broker zwischengespeichertes Token bliebe bis zum Ablauf gültig; daher den nächsten Lauf mit `-UseDeviceCode` starten. Eine aktivierte PIM-Rolle bleibt bis zum Ablauf aktiv. In jedem beteiligten Tenant wiederholen.

### Aufruf

Ein Member; das Konto wird in jedem Sign-in-Dialog gewählt:

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com'
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
```

Das Skript meldet sich zuerst nur am Master an. Erst wenn die Master-Prüfungen bestanden sind, öffnet es je Member ein zweites PowerShell-Fenster, in dem die bedienende Person das Member-Konto wählt. Das ist ein eigener Prozess, weil ein Prozess nur einen Graph-Kontext hält und der Master-Kontext für die spätere Bestätigung der Einladung bestehen bleiben muss. Das Master-Token wird nie für Member verwendet: Auch Aufrufe, die den Member nennen, etwa die Beziehungsliste mit `governedTenantId`, gehen an den **Master**; der Member ist dort nur ein Filterwert, und ohne Beziehung wird eine leere Liste erwartet. Ein HTTP 403 in diesem Schritt betrifft daher die Rolle des Master-Kontos und nicht eine fehlende Beziehung oder Berechtigung im Member.

Mit Gerätecode-Anmeldung (immer ein neues Token, auch wenn der Windows-Broker ein älteres zwischengespeichert hat):

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com'
    UseDeviceCode       = $true
}

.\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
```

```powershell
$params = @{
    GoverningTenantFqdn = 'master001.onmicrosoft.com'
    GovernedTenantFqdn  = 'member001.onmicrosoft.com', 'member002.onmicrosoft.com'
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
| `-UseDeviceCode` | nein | Meldet im Master und in jedem Member-Fenster per Gerätecode an (`Connect-MgGraph -UseDeviceCode`) statt über den Windows-Broker. Immer ein neues Token am Broker vorbei; nach einer Rollenaktivierung durch das Skript folgt genau eine weitere Anmeldung statt eines Abbruchs. Die erneute Anmeldung muss dasselbe Konto verwenden. Nicht nutzbar, wenn Conditional Access den Gerätecode-Flow sperrt. Siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role). |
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
2. `Connect-MgGraph` am Master (`-ContextScope Process`; optional mit `-UseDeviceCode`), mit Protokollierung von `DisableLoginByWAM` davor. Nach der Anmeldung werden Tenant-GUID, delegierte Anmeldung und alle Scopes lokal geprüft, bevor ein Graph-Aufruf erfolgt. Dann werden `Signed in as <account> in <tenant>` sowie `ContextScope`, `AuthType`, `TokenCredentialType` und `TokenIssued` ausgegeben. Bei Abweichung bricht der Lauf ab.
3. Rolle **Tenant Governance Administrator** (ersatzweise **Tenant Governance Relationship Administrator**) prüfen: Ist sie noch nicht aktiv, aber in PIM als `eligible` zugewiesen, aktiviert das Skript sie automatisch per `selfActivate` und wartet auf die Bereitstellung. Ist weder eine aktive noch eine aktivierbare Zuweisung vorhanden, bricht das Skript sofort ab. Danach prüft es, ob das Zugriffstoken die Rolle im Claim `wids` enthält. Ist das Token nachweislich vor dem Beginn der Rolle ausgestellt (unabhängig davon, wer sie aktiviert hat), folgt genau ein brokerfreier Browser-Versuch mit temporär deaktiviertem WAM; mit explizitem `-UseDeviceCode` folgt Gerätecode. Bleibt das Token stale, bricht der Lauf mit `fresh-token-required` vor Tenant-Governance-Aufrufen ab (siehe [Rolle aktiv, aber HTTP 403](#rolle-aktiv-aber-http-403-insufficient-directory-role)).
4. Je Member Tenant-ID auflösen und den **Modus** bestimmen (nur lesend, vor der ersten Member-Anmeldung). Die richtige Grenze ist: Das Vorhandensein einer aktiven Beziehung entscheidet über `onboarding` oder `reconciliation`; die Zuordnung zu einem vom Skript verwalteten Template entscheidet erst über den Abgleichsumfang. Die aktuelle Implementierung filtert diese beiden Fragen noch vor der Modusentscheidung gemeinsam; die erforderliche Trennung ist unter [Offene Code-Korrekturen](#offene-code-korrekturen) dokumentiert.
5. Gibt es Member im Modus `onboarding`, die Einstellung `canReceiveInvitations` prüfen; ist sie aus, bricht das Skript vor dem ersten Member-Terminal ab.
6. Je Member: Laufordner anlegen, Member-Terminal starten, auf den Status warten, die Einladung in Graph bestätigen und den Laufordner aufräumen. Mit `-Diagnostic`/`-Verbose` bleibt der Ordner für die Auswertung erhalten.

**Member-Terminal** (eigener PowerShell-Prozess mit eigenem Anmeldekontext, Fenstertitel nennt den Member):

1. `master-context.json` lesen; die `runId` muss zum Parameter passen.
2. Am Member anmelden; Kontext prüfen. Ist das Konto im Master-Tenant angemeldet, bricht der Member ab.
3. Rolle **Tenant Governance Administrator** prüfen und, falls noch nicht aktiv, automatisch per PIM (`selfActivate`) aktivieren. Fehlt sowohl eine aktive als auch eine aktivierbare Zuweisung, schreibt das Member-Terminal `status = failed` und bricht ab. Bei jedem nachweislich vor dem Rollenbeginn ausgestellten Token (unabhängig davon, wer die Rolle aktiviert hat) wird genau ein brokerfreier Browser-Versuch ausgeführt. Bleibt das Token stale, schreibt das Member-Terminal `status = fresh-token-required`. Mit explizitem `-UseDeviceCode` wird dafür Gerätecode verwendet.
4. Modus `onboarding`: Besteht eine gültige Einladung an den Master (`expirationDateTime` in der Zukunft), wird sie wiederverwendet, sonst wird eine neue gesendet.
5. Status in `member-status.json` schreiben (`started`, danach im Onboarding `invited`; terminal außerdem `fresh-token-required` oder `failed`). Im Reconciliation-Modus wird aktuell nur `started` geschrieben und vom Master als Ergebnis `Ready` interpretiert.
6. **Aktuelles Phase-1-Verhalten:** Der Member beendet seine Graph-Sitzung, sobald die Einladung gemeldet ist. Das Fenster bleibt danach lediglich zur lesbaren Ausgabe bis zur Eingabetaste offen; die Authentifizierung wird dadurch nicht beibehalten. **Für Phase 2 müssen Member-Prozess, Graph-Sitzung und Laufordner bis zur Annahme des Requests bestehen bleiben; erst danach darf der Master den Laufordner löschen.**

**Modi**

| Modus | Bedingung | Member-Terminal | Ergebnis `Status` |
| --- | --- | --- | --- |
| `onboarding` | Es besteht keine aktive Beziehung zwischen diesem Master und Member; unabhängig davon, ob die Beziehung in den Abgleichsumfang fällt | sendet oder verwendet die Einladung | `Invited` nach Bestätigung im Master |
| `reconciliation` | Eine aktive Beziehung zwischen diesem Master und Member besteht bereits | nur Anmeldung, keine Einladung | `Ready` |

Die Zuordnung einer Beziehung zu diesem Skript (`createdType = addOnTenant`, Template `default`, passendes Template) ist eine getrennte Frage für den späteren Abgleich. Eine nicht verwaltete Beziehung darf nicht als Beleg für fehlendes Onboarding gelten. **Die aktuelle Phase-1-Implementierung erfüllt diese Trennung noch nicht:** `Get-MemberPlan` wendet `Test-ManagedRelationship` bereits bei der Modusentscheidung an. Dadurch kann eine vorhandene, aber ausgefilterte Beziehung derzeit fälschlich zu `onboarding` führen. Diese Logik muss vor Phase 2 korrigiert und live validiert werden.

Weitere Ergebniswerte: `FreshTokenRequired` (Rolle aktiv, aber kein frisches rollenhaltiges Token), `Failed` (Fehler, Zeitüberschreitung, Fenster geschlossen) und `Planned` (nur `-WhatIf`). Ein Fehler bei einem Member stoppt den Stapel nicht; die Ausgabe ist je Member ein Objekt (`Member`, `Status`, `InvitationId`, `Duration`; weitere: `Mode`, `InvitationReused`, `DurationSeconds`, `Message`). Der Exitcode ist 1, wenn mindestens ein Member `Failed` oder `FreshTokenRequired` ist.

### Laufzustand (JSON-Dateien)

Master und Member tauschen betriebliche Parameter und Status aus, jedoch **keine Tokens, Passwörter, App-/Client-Secrets oder privaten Schlüssel**. Je Member gilt eine neue `RunId`:

```text
%LOCALAPPDATA%\GovernanceHandshake\<RunId>\
    master-context.json   Master an Member
    member-status.json    Member an Master
    member-transcript.txt nur mit -Diagnostic/-Verbose
```

- `master-context.json`: `runId`, `createdUtc`, `masterTenantId`, `masterTenantFqdn`, `masterTenantName`, `governedTenantFqdn`, `governedTenantId`, `mode`, `roleActivationDurationMinutes`, `roleActivationJustification`, `roleActivationTicketNumber`, `roleActivationTicketSystem`, `useDeviceCode`.
- `member-status.json`: `runId`, `updatedUtc`, `status`, `memberTenantId`, `memberTenantName`, `roleActivated`, `invitationId`, `expirationDateTime`, `invitationReused`, `error`.
- **Aktuelles Protokoll:** `started`, `invited`, `fresh-token-required`, `failed`. Im Reconciliation-Modus akzeptiert der Master derzeit `started` als Bereitschaft und gibt als Ergebnis `Ready` aus. **Ziel für den vollständigen Ablauf:** `started`, `invited`, `ready`, `fresh-token-required`, `failed`; der Member schreibt `ready` erst nach erfolgreicher Anmeldung und Rollenprüfung, und der Master wartet im Reconciliation-Modus ausdrücklich auf `ready`. Diese Erweiterung ist noch nicht implementiert.
- Die Dateien werden atomar geschrieben (Temp-Datei, dann Move), UTF-8 ohne BOM. Dateien mit abweichender `runId` werden ignoriert.
- Im Onboarding ist die Datei nur ein Signal: Der Master bestätigt die Einladung in Graph und verlässt sich nicht auf `member-status.json`.
- Die JSON-Dateien können Tenant-FQDNs, Tenant-IDs, eine PIM-Begründung und Ticketangaben enthalten. Angemeldete Konten, Tenant- und Einladungsdaten können zusätzlich in der optionalen Logdatei, im Transkript oder in der Konsole erscheinen. Diagnoseartefakte sind daher wie Betriebsprotokolle zu behandeln.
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
| Token nachweislich älter als aktive Rolle | Das Skript deaktiviert WAM temporär für genau eine Browser-Neuanmeldung (unabhängig davon, ob die Rolle durch dieses Skript, einen früheren Lauf oder im Portal aktiviert wurde), prüft Tenant/Konto/Scopes und `wids` und stellt die alte WAM-Einstellung in `finally` wieder her. Liefert die Neuanmeldung weiterhin ein altes Token, wird vor Tenant-Governance-Aufrufen `fresh-token-required` gemeldet. |
| HTTP 403 `Insufficient directory role`, Rolle laut PIM aktiv | Das Zugriffstoken enthält die Rolle nicht. Ist es nachweislich älter als die Rolle und bleibt auch nach der brokerfreien Neuanmeldung alt, führt dies zu `fresh-token-required`; ein einfacher Neustart wird nicht als Erneuerung empfohlen. Ist das Alter nicht nachweisbar, warnt das Skript und die 403-Antwort bleibt maßgeblich. |
| Gerätecode-Anmeldung scheitert (`-UseDeviceCode`) | Die Meldung nennt den Gerätecode (Code rechtzeitig und vollständig eingeben), MFA, Administratoreinwilligung und Conditional Access, der den Gerätecode-Flow sperren kann, sowie den ursprünglichen SDK-Fehler. Sie verweist nicht auf ein verdecktes WAM-Fenster. Bei einer erneuten Anmeldung stoppt ein abweichendes Konto vor dem nächsten Graph-Aufruf. |
| HTTP 403 bleibt nach Wiederholungen bestehen | Die Meldung beginnt mit dem realen Graph-`error.code` und `error.message`; mögliche Ursachen folgen nur noch als Hinweise. Es ist keine automatische Diagnose für fehlende Administratoreinwilligung. Zu prüfen sind mindestens Token-Scopes/Consent, angemeldeter Tenant und Benutzer, aktive oder replizierte PIM-Zuweisung und Conditional Access. |
| Fenster geschlossen oder Prozess beendet | Member `Failed`; vorher wird `member-status.json` ein letztes Mal gelesen. |
| Zeitüberschreitung | Member `Failed`, Member-Terminal wird beendet, nächster Member. |
| Member benötigt frisches Token | Member meldet `fresh-token-required`; Master zeigt `FreshTokenRequired` und fährt mit dem nächsten Member fort. Der Gesamtlauf endet mit Exitcode 1. |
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
- **`-UseDeviceCode`:** Das Konto wird im Browser gewählt. Bei einer Neuanmeldung muss es dem ersten Konto entsprechen; Tenant, delegierter Tokentyp und Scopes werden jedes Mal vor Graph geprüft. Der Code ist kurzlebig und kein Token; er erscheint im Fenster, wird nicht in die Logdatei geschrieben, kann aber im Member-Transkript (`-Diagnostic`) stehen. Conditional Access kann den Gerätecode-Flow sperren; dann bleibt nur der Weg ohne den Schalter.
- Die Master-Sitzung muss den ganzen Stapel überdauern. Bei vielen Membern `-RoleActivationDurationMinutes` im Rahmen der `ExpirationRule` erhöhen (z. B. `120`) oder den Lauf aufteilen.

### Abgleich der Beziehungen (für Phase 2 vorbereitet, nicht eingebunden)

Die Funktionen `Get-ReconciliationPlan`, `Compare-RelationshipWithTemplate`, `Get-PolicySignature` und `Compare-GovernanceVersion` sind implementiert und getestet, aber nicht in den Ablauf eingebunden.

- Beziehungen werden über `policySnapshot.policyId` dem Template zugeordnet, Templates ohne Beziehung gelten als `Missing`.
- Verglichen werden `policySnapshot.version` und die Version des Templates (`1`, `1.0` und `2` werden tolerant gelesen). Gleiche Version bedeutet aktuell, jede Abweichung `Stale`. Fehlt eine Version, entscheidet eine Signatur aus Gruppen, Rollen und Anwendungen. `policySnapshot.version` ist in Microsoft Learn nicht dokumentiert, steht aber in echten Antworten.
- Beziehungen ohne Template (`Orphans`) werden **nur gemeldet**, nie automatisch beendet. Eine Beziehung kann nicht gelöscht werden: Der Master kann nur `terminationRequestedByGoverningTenant` setzen, und erst der Member setzt `terminated`. Mit `terminated` werden laut Dokumentation die Ressourcen gelöscht, die bei der Erstellung der Beziehung im Member bereitgestellt wurden. Eine Terminierung braucht später einen eigenen Schalter (`-RequestTermination`) und `TenantGovernance-Relationship.ReadWrite.All`.
- Beziehungen mit `createdType = addOnTenant` oder dem Template `default` werden für den verwalteten Abgleichsbereich übersprungen. Das Überspringen darf nicht mit der Entscheidung gleichgesetzt werden, ob der Tenant bereits onboarded ist.

### Getestet und offen

**Offline geprüft** (Parser und vollständig gestubbte Anmeldung/PIM/Graph-Aufrufe): Onboarding, vorhandene Einladung, aktueller Reconciliation-Ablauf, Graph-Status/-Fehlerkörper, JWT-Claim-Auswertung, Sign-in-Protokollierung (`DisableLoginByWAM` vor `Connect-MgGraph`; `ContextScope`, `AuthType`, `TokenCredentialType` und `TokenIssued` danach), PIM-Rollenaktivierung, Gerätecode- und Brokerpfad, falscher Tenant, gemeinsamer Master-/Member-Tenant, delegierter Tokentyp, fehlende Scopes, anderes Konto bei der Neuanmeldung, `-WhatIf`, Stapel, Propagation und Konfiguration. Neu abgedeckt sind: WAM-off-Neuanmeldung bei bereits aktiver Rolle und nach Skript-Aktivierung (Erfolg sowie weiterhin altes Token), Wiederherstellung der ursprünglichen WAM-Einstellung nach Erfolg und Fehler, `fresh-token-required` in der Member-Brücke und `FreshTokenRequired` im Master bei fortgesetztem Batch. Keine dieser Simulationen beweist, ob der Standard-Graph-Client WAM live umgehen kann, woher ein zwischengespeichertes Token stammt oder dass Conditional Access einen Gerätecode-Flow zulässt.

**Teilweise live beobachtet, Handshake noch nicht abgeschlossen:** Im Master wurde der Consent-Dialog ausgelöst und eine Administratoreinwilligung erteilt. Ein Konto mit Consent-Recht, aber ohne aktive oder aktivierbare Tenant-Governance-Rolle, wurde anschließend erwartungsgemäß abgelehnt. Bei einem zweiten Konto erschien kein Consent-Dialog mehr; die aktivierbare Rolle wurde per PIM auf `Provisioned` gesetzt. Der folgende Tenant-Governance-Aufruf ergab HTTP 403, worauf das Skript (in einer früheren Fassung) eine erneute interaktive Anmeldung einleitete. Diese wurde mit `User canceled authentication` beendet; dadurch gab es kein neues Token und der Member-Plan wurde als `Failed` ausgegeben. Das Verhalten wiederholte sich mit einer späteren Fassung, die bei fehlender Rolle im Token die Anmeldung einmalig erneuerte: Das zusätzliche Fenster wurde abgebrochen und beendete den gesamten Lauf. Die automatische Erneuerung wurde deshalb entfernt. Der vollständige Handshake ist weiterhin nicht live validiert.

**Weitere Live-Beobachtung (Master, Rolle bereits aktiv):** Ein erneuter Lauf innerhalb des Aktivierungszeitraums erkannte die Rolle als aktiv, PIM-Aufrufe und `GET /me` funktionierten. Der erste Tenant-Governance-Aufruf (`GET governanceRelationships` mit dem Master-Token und `governedTenantId` als Filter) lieferte `HTTP 403`, `error.code = forbidden`, `Insufficient directory role` und nannte als akzeptierte Rollen: Global Administrator, Global Reader, Security Reader, Security Operator, Security Administrator, Tenant Governance Administrator, Tenant Governance Reader, Tenant Governance Relationship Administrator und Tenant Governance Relationship Reader. Der Member war an diesem Schritt nicht beteiligt.

**Live-Beobachtung der Token-Claims (Master):** Das Skript las den Claim `wids` lokal. Zwei Läufe lieferten dasselbe Token (ausgestellt 14:26 UTC, gültig bis 14:31 UTC am Folgetag), obwohl die Rolle ab 14:31 UTC aktiv war. Der Guard stoppte vor dem Tenant-Governance-Aufruf. Ein früheres Lab zeigte dasselbe Muster über mehrere PIM-Aktivierungen. Ein einfacher rerun ist damit als Erneuerungsweg widerlegt. Noch nicht live belegt sind die Wirksamkeit des temporären WAM-Aus-Versuchs mit der Standard-Client-ID und ein danach akzeptiertes Governance-Token.

**Nicht live geprüft** (vor Phase 2 testen):

1. Ein Request ohne vorherige Einladung.
2. Was mit der alten Beziehung passiert, wenn ein aktualisiertes Template angenommen wird.
3. Ob `Set-MgGraphOption -DisableLoginByWAM $true` mit der Standard-Client-ID tatsächlich Browser-Sign-in erzwingt und in diesem Tenant ein neues, rollenhaltiges Token liefert. Der Scriptpfad ist offline vollständig, die Wirksamkeit aber nicht live geprüft.
4. Ein vollständiger Lauf mit `-UseDeviceCode`: Erwartet werden ein neues Token mit der Rolle in `wids`, erfolgreiche Tenant-Governance-Aufrufe im Master und, bei einer Aktivierung durch das Skript, die einmalige erneute Gerätecode-Anmeldung in Master und Member. Offen ist außerdem, ob Conditional Access den Gerätecode-Flow in den beteiligten Tenants zulässt. Beobachtet ist bisher nur der Fall mit dem alten Broker-Token.
5. Erfolgreiche Anmeldung und vollständiger Ablauf **nach erteilter** Administratoreinwilligung in Master und jedem Member-Tenant. Der Consent- und Aktivierungsablauf im Master sowie das Ausbleiben eines Tokens nach Benutzerabbruch wurden beobachtet; die darauf folgende erfolgreiche Wiederanmeldung ist offen.
6. Das Feld `policySnapshot.version`.
7. Die serverseitigen Filter auf `governedTenantId` sowie die Form der Antwort auf `POST governanceInvitations`.
8. Das Verhalten des sichtbaren Fensters (`Start-Process`, `-File`) in der verwendeten Konsole, etwa Windows Terminal.
9. Das Verhalten des Governance-Dienstes, wenn zwischen Master und Member bereits eine Beziehung mit `createdType = addOnTenant`, Template `default` oder einem nicht verwalteten Template besteht.
10. Ob ein Konto mit aktiver **Global Administrator**-Rolle die Tenant-Governance-Aufrufe ohne Tenant-Governance-Rollenzuweisung ausführen darf. Die aktuelle Implementierung akzeptiert im Rollencheck nur `Tenant Governance Administrator` und im Master zusätzlich `Tenant Governance Relationship Administrator`. Für den lesenden Aufruf `GET governanceRelationships` nennt der Dienst selbst in der 403-Antwort auch Global Administrator, Global Reader und weitere Rollen als zulässig (siehe Live-Beobachtung oben); für Schreibaufrufe wie das Senden einer Einladung oder die Annahme eines Requests ist das nicht belegt.
11. Ob Rollen aus einer Gruppenzuweisung (`GOV-PIE-*`) im Claim `wids` stehen und welchen Beginn die Rolleninstanz dann hat. Davon hängt ab, ob ein altes Token nachweisbar ist oder nur gewarnt wird. Zu prüfen mit `-Diagnostic` (`RoleClaimCheck`, `TokenClaims`, `PimInstance`). Belegt ist dagegen: `OutputType HttpResponseMessage` stellt im installierten SDK den Authorization-Header bereit, und der Windows-Anmeldebroker liefert das alte, etwa 24 Stunden gültige Token auch nach einer Aktivierung weiter.
12. Dass `Disconnect-MgGraph -SignOutFromBroker` im installierten SDK (2.41.1) kein Konto aus dem Broker entfernt. Die Aussage ist aus dem SDK-Quelltext und den installierten DLLs abgeleitet (`GetAccountsAsync` ohne `ListOperatingSystemAccounts` liefert eine leere Liste), aber nicht live bestätigt.

**Offene Entscheidungen für Phase 2:** Zuordnung der Gruppen `tenantGroupBank`, `tenantGroupInhouse` und `tenantGroupResource` zu den Template-Präfixen (`Bnk`, `Atr`, `Res`; das Haupt-README nennt `Rss`); Phase 1 liest alle Gruppen und braucht die Zuordnung nicht. Außerdem: ob ein geändertes Template die bestehende Beziehung aktualisiert oder eine neue anlegt (siehe Live-Test 2), ob der vorgezogene Consent für Phase-2-/PIM-Schreibberechtigungen in Member-Tenants akzeptiert wird und ob eine aktive Global-Administrator-Rolle nach erfolgreichem Live-Test als Fallback akzeptiert werden soll.

### Offene Code-Korrekturen

Diese Punkte sind bewusst noch nicht als umgesetzt dokumentiert. Die vorgeschlagenen, kleinen Änderungen betreffen das Skript und müssen vor Phase 2 separat geprüft werden:

1. In `member-status.json` den Wert `ready` ergänzen, im Reconciliation-Modus nach erfolgreicher Anmeldung und Rollenprüfung schreiben und im Master als erwarteten Endstatus anerkennen; Tests für `started`, `ready`, `failed` und Timeout ergänzen.
2. Die Prüfung in `Get-MemberPlan` trennen: Aktive Beziehungen bestimmen die Existenz und damit `onboarding`/`reconciliation`; `createdType` und Template für den Abgleichsumfang werden erst danach ausgewertet. Bestehende, aber nicht verwaltete aktive Beziehungen dürfen keine neue Einladung auslösen.
3. Vor Phase 2 einen verbindlichen Logging-Ansatz festlegen: entweder ein gemeinsamer prozessübergreifender Mutex mit dokumentiertem Fehlerverhalten oder getrennte Master-/Member-Logdateien.
4. Die automatische PIM-Aktivierung nur auf ausdrücklichen Wunsch ausführen (etwa über einen Schalter `-ActivateRole`) und sonst bei einer nur aktivierbaren Rolle mit einer Anweisung abbrechen. Der aktuelle automatische WAM-Off-Versuch bleibt bis zur Live-Validierung ein Lab-Gate; schlägt er fehl, ist Lennarts Entscheidung zwischen Engine-Ausnahme, eigener Client-ID und explizitem Gerätecode erforderlich.

### Evaluation: AzureApiEngine statt Zwei-Fenster-Betrieb

Vor Phase 2 ist zu entscheiden, ob die interne AzureApiEngine die Anmeldung mit `Connect-MgGraph` und den zweiten Prozess je Member ersetzt. Die Auswertung der Engine und des Skripts `Set-EntraDomainFederation` samt kombinierter Ablauflogik steht in [AzureApiEngine-Evaluation.md](./AzureApiEngine-Evaluation.md). [Test-GovernanceEngineFit.ps1](./Test-GovernanceEngineFit.ps1) liefert im Lab die fehlenden Messwerte: zwei Tokens in einem Prozess, Consent über den Standard-Scope, MFA-Claim `amr` und die Rolle im Token nach der Aktivierung. Es sendet keine Einladung und ändert nur mit `-Activate` etwas (PIM-Aktivierung). `Invoke-GovernanceHandshake.ps1` bleibt bis zur Entscheidung unverändert.

**Live-Gate am 19. November 2026 bestanden:** Im historischen Gate wurden je ein Master- und Member-Konto über explizite Login-Hints angemeldet, beide Tokens enthielten die vorab erteilten Scopes und MFA, TGA war in beiden Tenants eligible, beide Aktivierungen wurden mit Status `Provisioned` angenommen, die jeweils zweite Anmeldung brachte die Rolle in `wids`, beide Tenant-Governance-Folgenaufrufe lieferten HTTP 200 und die parallele Zwei-Tenant-Prüfung ordnete beide Antworten korrekt zu. Der aktuelle Runbook- und Produktionspfad übergibt absichtlich keinen Hint; Tenant, Scopes und bei einer Neuanmeldung das UPN werden nach dem Sign-in geprüft. Das belegt die Engine-/Token-Architektur; Einladung, Request, Annahme und Terminierung sind damit weiterhin nicht live getestet.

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
    -Diagnostic

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 -Stage ActivationWhatIf `
    -GoverningTenantFqdn '<governing>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -ActivationRole 'Tenant Governance Administrator'

pwsh.exe -NoProfile -File .\governanceRelationships\Run-GovernanceEngineFit.ps1 -Stage Activate `
    -ApproveActivation `
    -GoverningTenantFqdn '<governing>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -ActivationRole 'Tenant Governance Administrator'
```

Sind Sie bereits im Ordner `governanceRelationships`, verwenden Sie `-File .\Run-GovernanceEngineFit.ps1` statt `.\governanceRelationships\Run-GovernanceEngineFit.ps1`. Jeder `pwsh.exe -File`-Aufruf startet bewusst einen neuen Prozess; das ist nach einem Modul-Rebuild erforderlich, damit .NET keine alte `AzureApiEngine.dll` weiterverwendet.

`-Stage Activate` ist die einzige Phase, die den PIM-Zustand ändert und verlangt zusätzlich `-ApproveActivation`. Tenant-Platzhalter werden vor einem Sign-in abgewiesen. Das Lab übergibt keinen Kontohinweis: Die bedienende Person wählt das Konto im Systembrowser. Vor dem ersten Graph-Aufruf prüft das Skript die Tenant-ID des Tokens und alle erforderlichen Scopes; es gibt `Signed in as <account> in <tenant>` aus. Eine fehlende oder abgebrochene interaktive Anmeldung endet mit `Sign-in did not complete for <tenant>` und einem Fehlerexit. Bei einer neuen Anmeldung nach PIM muss das UPN des ersten Tokens wiederverwendet werden. Bei bereits installiertem Engine-Modul kann `-EngineModulePath '<pfad>\AzureApiEngine.psd1'` übergeben werden; sonst baut das Runbook die mitgelieferte Quelle in `%LOCALAPPDATA%\AzureApiEngine-Lab\1.0.0`.

Nach einem Quell-Update das Runbook mit `pwsh.exe -NoProfile -File ...` in einem neuen Prozess starten. .NET kann eine bereits geladene DLL nicht aus einem laufenden PowerShell-Prozess entladen. Das Runbook bricht deshalb gezielt ab, wenn es einen anderen `AzureApiEngine.dll`-Pfad im Prozess erkennt, anstatt den alten Code mit neuer Konfiguration auszuführen. `-Stage PrepareModule` baut aktuell immer neu, erstellt bei einem gesperrten Altmodul ein frisches, zeitgestempeltes Modulverzeichnis und merkt sich den aktuellen Pfad.

Der erste Live-`ActivationWhatIf` zeigte zunächst drei fehlende delegierte Berechtigungen im Member-Tenant. Nach der zentralen Erteilung bestanden der erneute `ReadOnly`-Lauf und der anschließende `Activate`-Lauf vollständig. Die fehlenden Berechtigungen waren `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory` und `User.Read` für **Microsoft Graph Command Line Tools** (`14d82eec-204b-4c2f-b7e8-296a70dab67e`).

`Test-GovernanceEngineFit.ps1` prüft inzwischen alle Tenants vollständig, bevor überhaupt ein PIM-Schreibzugriff erlaubt wird. Fehlt bei einem Tenant Consent, die Rolle oder ein MFA-Claim für eine noch notwendige Aktivierung, bleibt die Phase für **alle** Tenants bei `activation-gate = skipped/fail`. Abhängige `pim-state`-/`role-in-token`-/`governance-api`-Prüfungen werden als `skipped` statt als weitere primäre Fehler ausgegeben; der Paralleltest läuft nur mit Tenants, deren `/me`-Prerequisite erfolgreich war.

Die Offline-Sicherheitsfälle werden mit Pester ausgeführt:

```powershell
Invoke-Pester .\governanceRelationships\Test-GovernanceEngineFit.Tests.ps1 -Output Detailed
```
