# Microsoft Entra Tenant Governance Toolkit

Das Toolkit verwaltet den Lebenszyklus von Governance-Beziehungen zwischen einem zentralen **Master-Tenant** und konfigurierten **Member-Tenants**. Es unterstützt das initiale Onboarding, die Bestandsaufnahme, den Soll-/Ist-Vergleich, kontrollierte Aktualisierungen und die sichere Bereinigung eindeutig klassifizierter Beziehungen.

Der empfohlene Einstieg für Atruvia ist:

```text
Start-GovernanceToolkit.ps1
```

Die übrigen Skripte sind fokussierte Direkteinstiege oder vorübergehend erhaltene Kompatibilitätspfade. Die vollständige Einordnung des Lieferumfangs steht in [ATRUVIA-FILE-AUDIT.md](./ATRUVIA-FILE-AUDIT.md).

> [!IMPORTANT]
> Die sichtbaren Menüoptionen und die historischen direkten `-Action`-Werte sind zwei getrennte Dispatch-Systeme. Gleiche Nummern haben nicht automatisch dieselbe Bedeutung.

## Aktueller Funktionsumfang

| Option | Operation | Zweck | Status |
|---|---|---|---|
| `[1]` | `Invoke-GovernanceTenantOnboarding` | Noch nicht verwaltete Member über den Drei-Wege-Handshake onboarden | Verfügbar |
| `[2]` | `Get-GovernanceTemplate` | Verwaltete Policy Templates und deren Zuweisungen anzeigen | Verfügbar |
| `[3]` | `Get-GovernanceRelationship` | Aktive, beendete oder alle Governance-Beziehungen anzeigen | Verfügbar |
| `[4]` | `Compare-GovernanceRelationship` | Aktive Beziehungen mit den aktuellen Templates vergleichen | Verfügbar |
| `[5]` | `Update-GovernanceRelationship` | Fehlende oder veraltete Beziehungen kontrolliert aktualisieren | Verfügbar |
| `[6]` | `Remove-GovernanceRelationshipCandidate` | Nachweislich verwaiste oder leere Beziehungen sicher beenden | Verfügbar |
| `[7]` | `Remove-GovernanceRelationship` | Ausgewählte aktive Beziehungen bewusst beenden | In Vorbereitung |

Option `[7]` zeigt ausschließlich den Hinweis `FUNKTION IN VORBEREITUNG`. Sie authentifiziert keinen Member, sendet keine Microsoft-Graph-Anfrage und verändert keinen Zustand.

## Fachliches Modell

### Master-Tenant

Die zentrale Governance-Instanz. Der Master definiert gemeinsame Vorgaben und verwaltet Governance Policy Templates, Requests und die Partnersicht auf Beziehungen.

### Member-Tenant

Eine eigenständige Organisation. Der Member behält die lokale Kontrolle und bestätigt den Zugriff, der über einen Governance Request angefordert wird.

### Governance Policy Template

Ein standardisiertes Regelwerk für Rollen, Gruppen, Anwendungen und Berechtigungen. Die unterstützten verwalteten Namenspräfixe sind:

| Tenant-Gruppe | Präfix | Beispiel |
|---|---|---|
| `tenantGroupBank` | `Bnk` | `Bnk-Tier0-01` |
| `tenantGroupInhouse` | `Atr` | `Atr-Tier1-02` |
| `tenantGroupResource` | `Rss` | `Rss-Tier0-01` |

### Governance Invitation

Die initiale Einladung eines Members an den Master. Eine Einladung kann mehrere Governance Requests tragen.

### Governance Request

Die konkrete Anforderung, einen bestimmten Template-Stand an einen Member zu übertragen. Ein Request wird im Member ausdrücklich angenommen.

### Governance Relationship

Die aktive Governance-Vereinbarung zwischen Master und Member. Die Beziehung speichert den angenommenen Template-Stand als Policy Snapshot.

Eine spätere Änderung am Template aktualisiert eine bestehende Beziehung nicht automatisch. Der neue Template-Stand wird erst nach einem neuen und angenommenen Request wirksam.

## Empfohlener Einstieg

Alle Befehle werden in **PowerShell 7.6 oder neuer** (`pwsh`) ausgeführt.

```text
$toolkitParameters = @{
    GoverningTenantFqdn         = '<master>.onmicrosoft.com'
    ConfigurationPath           = '.\governanceRelationships\<master>.onmicrosoft.com'
}

.\governanceRelationships\Start-GovernanceToolkit.ps1 @toolkitParameters
```

`ConfigurationPath` darf auf die Datei `governanceRelationships.json` oder auf deren Verzeichnis zeigen.

Beim Start:

1. wird die Konfiguration geprüft;
2. wird die AzureApiEngine geladen;
3. wird der Master authentifiziert;
4. werden Tenant, Konto, Scopes und Rolle validiert;
5. wird die konfigurierte Member-Liste geladen;
6. wird das Hauptmenü angezeigt.

Member werden beim Start nicht angemeldet. Eine Member-Anmeldung erfolgt nur, wenn die ausgewählte Operation sie tatsächlich benötigt. Jeder Member besitzt einen isolierten Authentifizierungskontext.

Atruvia konfiguriert alle vom Toolkit verwendeten PIM-Rollen für genau zwei Stunden. Das Toolkit fragt deshalb keine
Aktivierungsdauer ab, sondern fordert bei jeder erforderlichen initialen Aktivierung und jeder mit
`-RenewExpiringRole` ausdrücklich freigegebenen Erneuerung genau 120 Minuten (`PT2H`) an. Der angezeigte Aktivierungszeitraum
wird weiterhin aus der von Microsoft Entra PIM zurückgegebenen Zuweisung übernommen; ist diese kürzer oder später
abweichend, zeigt das Toolkit die tatsächlich gewährte Zeit an. Bei einer Ablehnung der Zwei-Stunden-Anforderung wird
keine andere Dauer probiert.

## Voraussetzungen

### Laufzeit

- PowerShell 7.6 oder neuer in `pwsh`, nicht Windows PowerShell 5.1.
- Interaktiver Arbeitsplatz mit Systembrowser.
- Windows, Linux oder macOS gemäß dem gelieferten AzureApiEngine-Build.
- Nach einem Austausch geladener Engine-Binärdateien ein neues `pwsh`-Fenster öffnen.

Version prüfen:

```text
$PSVersionTable.PSVersion
```

### AzureApiEngine

Der entpackte Ordner `AzureApiEngine` ist eine Laufzeitabhängigkeit und muss erhalten bleiben. Die Skripte laden nicht aus `AzureApiEngine.zip`.

Standardpfad:

```text
governanceRelationships\AzureApiEngine
```

Alternativer Pfad:

```text
-EngineModulePath '<Pfad zu AzureApiEngine oder AzureApiEngine.psd1>'
```

Falls Windows die Dateien nach dem Download blockiert:

```text
Get-ChildItem .\governanceRelationships\AzureApiEngine -Recurse -File | Unblock-File
```

### Administratoreinwilligung

Atruvia erteilt die benötigten delegierten Microsoft-Graph-Berechtigungen je Tenant vorab für **Microsoft Graph Command Line Tools**. Das Toolkit fordert keine Administratoreinwilligung an und erteilt sie nicht.

Fehlende Scopes beenden die jeweilige Operation vor dem ersten unzulässigen Graph-Aufruf. Die Fehlermeldung nennt Tenant, Konto und fehlenden Scope.

### Rollen

Für Onboarding, Inventur, Vergleich und Aktualisierung gilt grundsätzlich:

1. `Tenant Governance Administrator`, bereits aktiv;
2. `Tenant Governance Administrator`, in PIM aktivierbar;
3. `Global Administrator`, bereits aktiv, mit Warnung;
4. `Global Administrator`, in PIM aktivierbar, mit Warnung.

Für Option `[6]` gilt im Member eine getrennte Rollenfolge:

1. `Tenant Governance Relationship Administrator`;
2. `Global Administrator` als Fallback mit Warnung.

`Tenant Governance Administrator` allein wird für die Beendigung einer Beziehung nicht verwendet.

### PIM

- Rollen werden nur bei tatsächlichem Bedarf aktiviert.
- Atruvia konfiguriert alle vom Toolkit verwendeten Rollen für höchstens zwei Stunden; das Toolkit fordert deshalb
  bei jeder erforderlichen Aktivierung unverändert 120 Minuten (`PT2H`) an.
- Es gibt keine interaktive Dauerauswahl und keinen Retry mit einer kürzeren oder längeren Dauer.
- Der angezeigte Aktivierungszeitraum stammt aus der von Microsoft Entra PIM zurückgegebenen Zuweisung.
- Eine Aktivierung erfordert anschließend eine neue Anmeldung, damit die Rolle im `wids`-Claim des Tokens erscheint.
- Rollen werden am Ende eines Laufs nicht automatisch deaktiviert.
- Eine bald ablaufende PIM-Aktivierung wird nur mit `-RenewExpiringRole` und ebenfalls für genau 120 Minuten erneuert.
- Für Erneuerungen gelten die bestehenden Schutzregeln gegen eine zu frühe Deaktivierung und eine fehlgeschlagene Neuaktivierung.

## Konfiguration

Pro Master wird eine Datei nach folgendem Muster verwendet:

```text
governanceRelationships\<master>\governanceRelationships.json
```

Beispiel:

```json
{
  "iamStage": "Integration",
  "governanceTenantPrimaryDomain": "<master>.onmicrosoft.com",
  "governanceTenantId": "",
  "tenantGroupBank": [
    {
      "tenantPrimaryDomain": "<member-a>.onmicrosoft.com",
      "tenantId": "",
      "memberName": "Member A"
    }
  ],
  "tenantGroupInhouse": [],
  "tenantGroupResource": []
}
```

### Regeln

- `governanceTenantPrimaryDomain` muss zum gewählten Master passen.
- Ein Member muss genau einer Tenant-Gruppe angehören.
- Mehrfache Gruppenzuordnung ist ungültig und wird nie geraten.
- `tenantId` und `governanceTenantId` dürfen leer sein; die IDs werden zur Laufzeit aufgelöst.
- `memberName` ist der optionale freundliche Anzeigename.
- Die Konfiguration speichert keine Tokens, Anmeldeinformationen oder Secrets.

### Mitgelieferte Konfigurationen

| Konfiguration | Einordnung |
|---|---|
| `6hys28.onmicrosoft.com` | Entwicklungs-/Laborkonfiguration |
| `bankenit00003681e06.onmicrosoft.com` | Historische Entwicklungskonfiguration; derzeit wegen doppelter Gruppenzuordnung nicht operational verwenden |
| `bankenit00003681n06.onmicrosoft.com` | Atruvia-orientierte Integrationskonfiguration |

Es ist keine freigegebene Produktionskonfiguration enthalten. Vor jedem Lauf muss die richtige Umgebung ausdrücklich gewählt und geprüft werden.

## Betriebsmodell

Das Toolkit trennt fachliche Absichten bewusst:

```text
Einbinden  ->  Ermitteln  ->  Vergleichen  ->  Aktualisieren  ->  Bereinigen
```

- Option `[1]` ist ausschließlich für initiales Onboarding zuständig.
- Optionen `[2]` und `[3]` sind reine Inventuren.
- Option `[4]` ist die maßgebliche read-only Bewertung.
- Option `[5]` verarbeitet sichere `Missing`- und `Stale`-Elemente.
- Option `[6]` verarbeitet ausschließlich sichere `Orphan`- und `Empty`-Kandidaten.
- Option `[7]` bleibt für die bewusste Entfernung ausgewählter aktiver Beziehungen reserviert.

Microsoft Graph bleibt die Quelle der Wahrheit. Ein erneuter Lauf bewertet den aktuellen Graph-Zustand neu; es gibt keine lokale Zustandsdatenbank.

## Sichtbare Operationen

## [1] Member onboarden

**Operation:** `Invoke-GovernanceTenantOnboarding`

### Zweck von Option [1]

Bindet ausschließlich konfigurierte Member ohne aktive Governance-Beziehung ein. Bereits onboardete Member werden nicht erneut onboardet.

### Ablauf

```text
Member -> Master   Einladung erstellen oder wiederverwenden
Master -> Member   fehlende Initial-Requests je Template anlegen
Member             Requests ausdrücklich annehmen
Master             aktive Beziehungen und Versionen verifizieren
```

### Kandidatenzustände

| Zustand | Bedeutung |
|---|---|
| `NotOnboarded` | Keine aktive Beziehung, keine gültige Einladung, kein passender offener Initial-Request |
| `PendingOnboarding` | Einladung oder Initial-Request vorhanden; der Ablauf kann fortgesetzt werden |
| `AlreadyOnboarded` | Mindestens eine aktive Beziehung; keine Onboarding-Mutation |
| `ResolutionFailed` | Tenant, Konfiguration oder Discovery-Zustand nicht zuverlässig auflösbar |

### Sicherheitsgrenzen von Option [1]

- keine Aktualisierung bestehender Beziehungen;
- keine Bereinigung;
- keine Terminierung;
- bereits onboardete Member lösen keine Member-Anmeldung aus;
- Request-Annahmen werden im Member ausdrücklich bestätigt;
- Erfolg erst nach Verifikation der erwarteten Template-ID und Version.

Direkte Kandidatenermittlung:

```text
$candidateParameters = @{
    GoverningTenantFqdn = '<master>.onmicrosoft.com'
    ConfigurationPath   = '.\governanceRelationships\<master>.onmicrosoft.com'
}

$candidates = .\governanceRelationships\Find-GovernanceTenantOnboardingCandidate.ps1 @candidateParameters
```

Direktes Onboarding eines Members:

```text
$onboardingParameters = @{
    GoverningTenantFqdn  = '<master>.onmicrosoft.com'
    ConfigurationPath    = '.\governanceRelationships\<master>.onmicrosoft.com'
    GovernedTenantFqdn   = '<member>.onmicrosoft.com'
}

$result = .\governanceRelationships\Invoke-GovernanceTenantOnboarding.ps1 @onboardingParameters
```

## [2] Templates anzeigen

**Operation:** `Get-GovernanceTemplate`

### Zweck von Option [2]

Liest die Governance Policy Templates im Master und zeigt die verwalteten Templates mit Rollen- und Anwendungszuweisungen an.

### Eigenschaften von Option [2]

- reine Master-Operation;
- vollständige Pagination;
- `default` wird ausgeschlossen;
- lokale Klassifikation von `Bnk`, `Atr` und `Rss`;
- keine Member-Anmeldung;
- keine Graph-Schreiboperation;
- fehlende oder ungültige Assignment-Daten werden als nicht verfügbar behandelt, nicht als leere Liste.

Direkter Aufruf:

```text
$templates = .\governanceRelationships\Get-GovernanceTemplate.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com'
```

Mit Member-spezifischem Präfix:

```text
$templates = .\governanceRelationships\Get-GovernanceTemplate.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\<master>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com'
```

## [3] Beziehungen anzeigen

**Operation:** `Get-GovernanceRelationship`

### Zweck von Option [3]

Zeigt Governance-Beziehungen für alle konfigurierten Member oder einen ausgewählten Member.

### Filter

- nur aktive Beziehungen;
- nur beendete Beziehungen;
- alle Beziehungen.

### Eigenschaften von Option [3]

- reine Master-Operation;
- keine Member-Anmeldung;
- keine Mutation;
- Beziehungen unkonfigurierter Tenants werden aus der sichtbaren Standardansicht ausgeschlossen;
- unbekannte zukünftige Statuswerte bleiben in der Ansicht `Alle` erhalten;
- stabile Identität über Relationship-, Tenant- und Template-IDs.

Direkter Aufruf:

```text
$relationships = .\governanceRelationships\Get-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -RelationshipStatus All
```

## [4] Soll- und Istzustand vergleichen

**Operation:** `Compare-GovernanceRelationship`

### Zweck von Option [4]

Vergleicht die geltenden Templates mit aktiven Beziehungen und aktuellen Requests. Option `[4]` ist die maßgebliche Bewertungsquelle für Optionen `[5]` und `[6]`.

### Beziehungszustände

| Zustand | Bedeutung |
|---|---|
| `Current` | Aktive Beziehung entspricht der aktuellen Template-Version |
| `Missing` | Für ein geltendes Template fehlt eine aktive Beziehung |
| `Stale` | Aktive Beziehung enthält eine ältere Template-Version |
| `Empty` | Template liefert nachweislich gültige und leere Rollen- und Anwendungslisten |
| `Orphan` | Aktive Beziehung verweist auf keine Template-ID des vollständigen Master-Inventars |
| `OtherGroup` | Beziehung gehört zu einem bekannten Template außerhalb der konfigurierten Gruppe |
| `DataUnavailable` | Für eine sichere Bewertung fehlen verlässliche Daten |

Requestzustände werden getrennt bewertet:

- `None`
- `Pending`
- `DuplicatePending`
- `Unknown`

### Sicherheitsgrenzen von Option [4]

- ausschließlich Master-Lesezugriffe;
- keine Member-Anmeldung;
- keine Mutation;
- fehlende Assignment-Eigenschaften sind `DataUnavailable`, niemals `Empty`;
- Duplikate bleiben mit ihren IDs sichtbar;
- Identitäten werden über Tenant- und Objekt-IDs abgeglichen, nicht über Namen oder Arraypositionen.

Direkter Assessment-Aufruf:

```text
$assessment = .\governanceRelationships\Compare-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\<master>.onmicrosoft.com' `
    -AssessmentContract
```

## [5] Fehlende und veraltete Beziehungen aktualisieren

**Operation:** `Update-GovernanceRelationship`

### Zweck von Option [5]

Verarbeitet ausschließlich sichere `Missing`- und `Stale`-Elemente bereits onboardeter Member.

### Liest

- ein frisches Assessment aus Option `[4]`;
- Templates;
- Beziehungen;
- Requests und deren aktuellen Status.

### Schreibt

- erstellt erforderliche Governance Requests im Master;
- nimmt ausschließlich die Request-IDs des freigegebenen Plans im betroffenen Member an;
- verifiziert anschließend die resultierenden Beziehungen im Master.

### Requestregeln

Ein bestehender Request wird nur wiederverwendet, wenn folgende Werte eindeutig passen:

- Request-ID;
- Master-Tenant-ID;
- Member-Tenant-ID;
- Template-ID;
- Zielversion;
- Status `pending`;
- gültige zukünftige Ablaufzeit.

Historische Requests mit `accepted`, `rejected` oder `expired` sind Audit-Historie. Sie werden nicht als aktuelle Pending-Arbeit behandelt und blockieren keine erforderliche Neuerstellung.

### Zustandsgrenzen

| Zustand | Verhalten von `[5]` |
|---|---|
| `Missing` | neuen Request erstellen oder einen passenden Pending Request wiederverwenden |
| `Stale` | neue Template-Version anfordern und den Übergang verifizieren |
| `Current` | keine Änderung |
| `Orphan`, `Empty` | keine Änderung; an Option `[6]` verweisen |
| `OtherGroup` | ausgeschlossen, kein Fehler |
| Onboarding erforderlich | keine Änderung; an Option `[1]` verweisen |

### Plan und Bestätigung

Vor dem ersten POST zeigt das Toolkit einen vollständigen Aktualisierungsplan. `[F]` startet nur die im Plan aufgeführten Aktionen. Inkonsistente Pläne werden nicht ausführbar angeboten.

`-WhatIf`:

- erzeugt den Plan;
- meldet keinen Member an;
- sendet keine Graph-Schreiboperation.

`-Confirm:$false` ist bei Option `[5]` die explizite Automatisierungsfreigabe für Plan- und Request-Bestätigungen. Diese Semantik gilt nicht für Option `[6]`.

Direkte Vorschau:

```text
$update = .\governanceRelationships\Update-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\<master>.onmicrosoft.com' `
    -WhatIf
```

### Bestätigung der Requests

Im Member wird jeder Request einzeln bestätigt:

- `[J]` diesen Request annehmen;
- `[A]` diesen und alle weiteren Requests dieses Members annehmen;
- `[N]` diesen Request ablehnen;
- `[K]` diesen und alle weiteren Requests dieses Members ablehnen;
- `[S]` die weitere Annahme für den verbleibenden Update-Lauf anhalten;
- `[?]` Hilfe.

`[A]` und `[K]` gelten nur für den aktuellen Member. Nach `[S]` bleiben alle noch nicht angenommenen Requests offen, auch die der folgenden Member; bereits angenommene Requests werden weiterhin verifiziert. Eine leere Eingabe gilt als `[N]`.

### Verifikation

Für `Missing` wird genau eine aktive Beziehung mit Zielversion erwartet.

Für `Stale` gilt als Erfolg:

- dieselbe aktive Relationship-ID besitzt die Zielversion; oder
- die alte Relationship-ID ist nicht mehr aktiv und genau eine neue aktive Beziehung besitzt die Zielversion.

Mehrere finale aktive Beziehungen für dasselbe Template sind kein Erfolg.

### Teilfortschritt

- Ablehnungen, Fehler und Blockierungen eines Items verhindern nicht die sichere Verarbeitung unabhängiger Items.
- Ein abgelehnter Request bleibt pending und kann in einem späteren Lauf wiederverwendet werden.
- Ein erneuter Lauf erzeugt keinen zweiten Request, wenn ein gültiger Pending Request existiert.

### Besondere Fälle

- Ein offener Request für eine bereits aktuelle Beziehung wird nicht automatisch angenommen; das Element wird blockiert und muss geprüft werden.
- Ein angenommener Request der Zielversion, der höchstens 60 Minuten alt ist und noch keine sichtbare Beziehung hat, wird zuerst im Master verifiziert, bevor ein neuer Request erstellt wird.
- Plan und Ergebnis unterscheiden `Blockierte Member` (keine ausführbare Arbeit wegen blockierter Elemente) von `Blockierte Elemente` (einzelne blockierte Templates).
- Das Ergebnis weist je ausgeführtem Element den Beziehungsübergang aus, zum Beispiel `Im vorhandenen Beziehungsobjekt aktualisiert` (`InPlaceUpdated`), `Neue Beziehung erstellt` (`CreatedNewRelationship`) oder `Beziehung ersetzt` (`ReplacedRelationship`).

## [6] Verwaiste und leere Beziehungen bereinigen

**Operation:** `Remove-GovernanceRelationshipCandidate`

### Zweck von Option [6]

Beendet ausschließlich nachweislich sichere `Orphan`- oder `Empty`-Beziehungen. Jede Beziehung wird separat geplant, erneut geprüft, bestätigt und verifiziert.

Option `[6]`:

- onboardet keinen Member;
- erstellt oder akzeptiert keine Requests;
- aktualisiert keine `Missing`- oder `Stale`-Beziehung;
- ändert keine Konfigurationsdatei;
- entfernt keinen Member;
- beendet keine `Current`- oder `OtherGroup`-Beziehung;
- beendet nie pauschal alle Beziehungen eines Members.

### Kandidatentypen

| Typ | Sichere Bedingung |
|---|---|
| `Orphan` | Die Snapshot-Template-ID fehlt im vollständig und fehlerfrei gelesenen Master-Inventar; die direkte Template-Abfrage bestätigt unmittelbar vor der Rückfrage `HTTP 404` |
| `Empty` | Das aktuelle verwaltete Template liefert Rollen und Anwendungen nachweislich, strukturell gültig und leer; dieser Zustand wird unmittelbar vor der Rückfrage erneut gelesen |

Nicht gelieferte, fehlerhafte oder teilweise gelieferte Assignment-Daten sind niemals `Empty`.

### Ausschlüsse und Blockierungen

| Zustand | Verhalten von `[6]` |
|---|---|
| `OtherGroup` | ausgeschlossen, keine Änderung |
| `Current` | nicht anwendbar |
| `Missing`, `Stale` | ausgeschlossen, an Option `[5]` verweisen |
| `default`, `addOnTenant` | nie Kandidat |
| doppelte aktive Beziehungen | blockiert |
| unvollständiges Template-Inventar | blockiert |
| Snapshot nicht lesbar | blockiert |
| `governedTenantCanTerminate = false` | blockiert |
| unbekannter Beziehungsstatus | blockiert |

### Planfreigabe

`[F] Mit Einzelbestätigungen fortfahren` erlaubt ausschließlich:

- die Member-Anmeldung;
- die unmittelbare Revalidierung;
- die individuelle Bestätigung.

`[F]` beendet keine Beziehung.

### Member-Rolle und Scope

Option `[6]` verwendet im Member:

- `TenantGovernance-Relationship.ReadWrite.All`;
- `Tenant Governance Relationship Administrator`;
- ersatzweise `Global Administrator` mit Warnung.

PIM wird erst nach der ersten gültigen individuellen Bestätigung aktiviert. Werden alle Kandidaten abgelehnt oder hat sich der Zustand geändert, erfolgt keine Aktivierung.

### Revalidierung

Vor jeder Rückfrage liest der Master die exakte Relationship-ID erneut und prüft:

- Relationship-ID;
- Governing- und Governed-Tenant-ID;
- Member-Zuordnung;
- Template-ID und Version;
- Status `active`;
- `createdType`;
- Beendigungsrichtlinie;
- Snapshot-Verfügbarkeit;
- Kandidatentyp;
- neue Duplikate.

Ein veralteter Plan wird nie gepatcht. Fachliche Änderungen ergeben `SkippedStateChanged`; nicht belegbare Zustände werden blockiert.

### Auswirkung

Vor der Bestätigung zeigt das Toolkit den gespeicherten Snapshot mit:

- Rollen und Rollen-IDs;
- Gruppen und Gruppen-IDs;
- Anwendungen und App-IDs;
- Service-Principal-Objekt-IDs;
- Berechtigungen;
- Rollen, die über andere aktive Beziehungen erhalten bleiben;
- Rollen, die entfallen würden.

Für ein gelöschtes Template wird kein Name erfunden. Es erscheint als `Nicht mehr vorhandenes Template` mit der exakten Template-ID.

### Individuelle Bestätigung

Die Beendigung erfordert die ersten acht Zeichen der angezeigten Relationship-ID.

Beispiel:

```text
Relationship-ID: c93dc7e9-3086-4468-8c25-64016d410377
Bestätigung:      c93dc7e9
```

- Groß-/Kleinschreibung ist unerheblich.
- Leerraum wird entfernt.
- eine falsche Eingabe wird wiederholt;
- `[A]` lehnt genau diesen Kandidaten ab;
- `[S]` stoppt den verbleibenden Bereinigungslauf;
- `[?]` zeigt Hilfe;
- Enter, `J`, Sammelantworten oder die vollständige ID sind keine gültige Bestätigung.

### PATCH

Nach der letzten exakten Prüfung sendet das Toolkit im Member genau einen Aufruf:

```text
PATCH /v1.0/directory/tenantGovernance/governanceRelationships/{id}

{
  "status": "terminated"
}
```

Es gibt keinen automatischen zweiten PATCH und keinen Beta-Fallback.

### Strenge Verifikation

Verifiziert ist ausschließlich:

```text
status = terminated
```

für dieselbe Relationship-ID mit derselben Governing-Tenant-ID, Governed-Tenant-ID und Template-ID.

Folgende Zustände sind kein verifizierter Erfolg:

- `HTTP 404`;
- Beziehung fehlt;
- `terminationRequestedByGoverningTenant`;
- `unknownFutureValue`;
- ein anderer lediglich nicht aktiver Status;
- abweichende Identitätsfelder.

### WhatIf und Automation

| Modus | Verhalten |
|---|---|
| Interaktiv | Plan, `[F]/[A]`, danach Revalidierung und individuelle Bestätigung |
| `-WhatIf` | nur Master-Lesezugriffe und Plan; keine Member-Anmeldung, kein PATCH |
| `-Confirm:$false` | keine Member-Anmeldung, kein PATCH; niemals Freigabe |
| nicht interaktiv | keine Rückfrage, keine Member-Anmeldung, kein PATCH |

### Selbstaussperrung

Beziehungen, die eine Rolle der aktuellen delegierten Sitzung tragen, werden zuletzt verarbeitet. Würde nach der Beendigung keine verbleibende aktive Beziehung die benötigte Sitzungsrolle gewähren, wird der Kandidat blockiert.

### Teilfortschritt und Wiederaufnahme

- Ein abgelehnter Kandidat betrifft nur dieses Item.
- Ein geänderter Zustand betrifft nur dieses Item.
- Ein fehlgeschlagener PATCH betrifft nur dieses Item, außer bei einer beschädigten Sitzung oder einem offenen Schutzschalter.
- Ein Verifikationstimeout wird getrennt als unverifiziert erhalten.
- `[S]` bewahrt abgeschlossene Ergebnisse und markiert verbleibende Items als `NotAttempted`.
- Ein erneuter Lauf bewertet Microsoft Graph neu und beendet keine Beziehung doppelt.

Direkte Vorschau:

```text
$cleanup = .\governanceRelationships\Remove-GovernanceRelationshipCandidate.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\<master>.onmicrosoft.com' `
    -GovernedTenantFqdn '<member>.onmicrosoft.com' `
    -WhatIf
```

## [7] Gezielte Entfernung aktiver Beziehungen

**Status:** In Vorbereitung

Option `[7]` ist für die bewusste administrative Beendigung ausgewählter aktiver Beziehungen vorgesehen. Sie ist bewusst von der regelbasierten Orphan-/Empty-Bereinigung in Option `[6]` getrennt.

Aktuell wird keine Fachoperation ausgeführt.

## Authentifizierung und Sitzungsisolation

- Master und Member werden in getrennten Sitzungszuständen geführt.
- Tokens werden nach Tenant und Scope getrennt gehalten.
- Ein Konto-Hinweis darf nur beim erneuten Besuch desselben Tenants verwendet werden.
- Ein Konto eines anderen Members wird nie übernommen.
- Vor dem ersten Graph-Aufruf werden Tenant-ID, delegierter Tokentyp, Konto und Scopes geprüft.
- Nach einer PIM-Aktivierung muss dasselbe Konto erneut angemeldet werden.
- Tokens bleiben ausschließlich im Prozessspeicher.
- Access Tokens, Refresh Tokens und Authorization Header werden nicht protokolliert.

## Anmeldung mit einem Master-Konto im Member (GDAP)

Ein autorisiertes Master-Konto kann sich über Delegation im Member anmelden. Ein solches Konto besitzt im Member üblicherweise kein Benutzerobjekt; die effektive Rolle wird aus dem Token-Claim `wids` geprüft.

Voraussetzungen:

- Mitgliedschaft in der passenden Master-Gruppe;
- die Rolle ist im Policy Snapshot der aktiven Beziehung an diese Gruppe delegiert;
- ein frisches Token nach Zuweisung oder Beziehungsänderung;
- der erwartete Rollen-Claim ist im Token vorhanden.

Bei erkannter Delegation:

- keine `/me`- oder PIM-Abfrage im Member;
- keine Member-PIM-Aktivierung;
- keine zweite Anmeldung wegen PIM;
- die Restlaufzeit wird aus dem Token bestimmt.

Falls der Rollen-Claim fehlt, wird die Operation beendet und die Gruppenmitgliedschaft, Template-Zuweisung und aktive Beziehung müssen geprüft werden.

## Berechtigungen

Alle Berechtigungen sind delegiert.

### Interaktives Toolkit im Master

Die Startsitzung verwendet eine gemeinsame Scope-Union für die verfügbaren Operationen:

- `TenantGovernance-Setting.Read.All`
- `TenantGovernance-Invitation.Read.All`
- `TenantGovernance-Relationship.Read.All`
- `TenantGovernance-Request.ReadWrite.All`
- `TenantGovernance-PolicyTemplate.Read.All`
- `RoleEligibilitySchedule.Read.Directory`
- `RoleAssignmentSchedule.ReadWrite.Directory`
- `User.Read`

### Direkte Template-Inventur

- `TenantGovernance-PolicyTemplate.Read.All`
- PIM-Grundscopes
- `User.Read`

### Direkter Vergleich und Update-Assessment

- `TenantGovernance-Relationship.Read.All`
- `TenantGovernance-Request.ReadWrite.All`
- `TenantGovernance-PolicyTemplate.Read.All`
- PIM-Grundscopes
- `User.Read`

### Member für Onboarding und Request-Annahme

- `TenantGovernance-Invitation.ReadWrite.All`, soweit Einladung erforderlich;
- `TenantGovernance-Request.ReadWrite.All`;
- PIM-Grundscopes;
- `User.Read`.

### Member für Option `[6]`

- `TenantGovernance-Relationship.ReadWrite.All`;
- PIM-Grundscopes;
- `User.Read`.

Option `[6]` benötigt keine Invitation-, Request- oder Settings-Scopes im Member.

## Microsoft-Graph-Operationen

| Operation | API | Tenant |
|---|---|---|
| Benutzer- und PIM-Abfragen | v1.0 | Master/Member |
| Templates lesen | v1.0 | Master |
| Beziehungen lesen | v1.0 | Master |
| Einladungen lesen/erstellen | v1.0 | Master/Member |
| Requests lesen | v1.0 | Master/Member |
| Request erstellen | v1.0, bei beobachteter Bind-Property-Ablehnung einmaliger Beta-Fallback | Master |
| Request annehmen | v1.0 | Member |
| Beziehung per ID revalidieren | v1.0 | Master |
| Beziehung beenden | v1.0, kein Beta-Fallback | Member |
| Beendigung per ID verifizieren | v1.0 | Master |

Der Beta-Fallback gilt ausschließlich für die Erstellung eines Governance Requests. Die Verwendung von Beta-Endpunkten in Produktionsumgebungen ist mit dem Service Owner zu klären.

## Wiederholungen und Transport

Alle Graph-Aufrufe laufen über die gelieferte AzureApiEngine und die zentrale Transportfunktion.

Aktuell wiederholt werden:

- HTTP 429;
- bekannte Gruppenreplikationsfehler;
- bestimmte HTTP-404-Propagationseffekte beim Lesen von Einladungen und Requests;
- einmalig HTTP 403 nach einer Rollenaktivierung.

Aktuell nicht wiederholt werden:

- HTTP 502;
- HTTP 503;
- HTTP 504.

`Retry-After` wird derzeit nicht ausgewertet.

Ein mehrdeutiger Fehler beim Terminierungs-PATCH wird nicht durch einen zweiten PATCH beantwortet. Option `[6]` prüft zuerst den tatsächlichen Zustand der exakten Relationship-ID.

## Ergebnisse, Logging und Diagnosen

### Strukturierte Ergebnisse

Jede fokussierte Operation liefert strukturierte Objekte. Konsolentext ist Darstellung und keine Automationsschnittstelle.

Wichtige gemeinsame Felder:

- Member-Name, FQDN und Tenant-ID;
- Ausführungsstatus;
- Start, Ende und Dauer;
- Authentifizierungsidentität;
- Fehler und sichere Diagnosen;
- operationseigene Items.

Sicherheitskritische IDs bleiben in den Ergebnisobjekten erhalten, insbesondere:

- Invitation-ID;
- Request-ID;
- Relationship-ID;
- Template-ID;
- Governing- und Governed-Tenant-ID.

### Logdatei

`-LogPath` schreibt eine fortlaufende UTF-8-Logdatei in UTC. Das Zielverzeichnis muss existieren.

Die Logdatei enthält:

- Tenant- und Objekt-IDs;
- Konten;
- Entscheidungen;
- sichere Fehlerdetails;
- Graph-Korrelationsinformationen, soweit verfügbar.

Sie enthält nicht:

- Access Tokens;
- Refresh Tokens;
- Authorization Header;
- Secrets;
- vollständige vertrauliche Antwortkörper.

### Diagnostic

`-Diagnostic` zeigt zusätzliche Detailzeilen auf der Konsole. Die Business-Logik und Ergebnisobjekte ändern sich dadurch nicht.

### Fehlernavigation im Toolkit

Nach einem Laufzeitfehler bietet das Toolkit:

- `[D]` Diagnosedetails;
- `[R]` Vorgang erneut versuchen;
- `[H]` zurück zum Hauptmenü.

Diagnosedetails werden vor der Ausgabe bereinigt.

## Konsolendarstellung

Das Toolkit verwendet strukturierte Phasenüberschriften, Symbole und Farben. Bei nicht geeigneten Hosts oder gesetztem `NO_COLOR` wird automatisch auf ASCII ohne Farben zurückgefallen.

Typische Symbole:

| Symbol | ASCII | Bedeutung |
|---|---|---|
| `✔` | `[OK]` | erfolgreich |
| `✖` | `[FEHLER]` | Fehler |
| `▲` | `[WARN]` | Warnung |
| `●` | `[INFO]` | Information |
| `→` | `[>]` | Aktion läuft |
| `?` | `[?]` | Operator-Eingabe erforderlich |

Die Logdatei enthält keine Farben, Rahmen- oder Symbolzeichen.

## Troubleshooting

| Meldung oder Symptom | Ursache | Maßnahme |
|---|---|---|
| `ScriptRequiresUnmatchedPSVersion` | Start in Windows PowerShell oder zu alter Version | `pwsh` 7.6 oder neuer verwenden |
| Engine-Modul nicht gefunden | AzureApiEngine fehlt oder Pfad ist falsch | entpackten Ordner prüfen oder `-EngineModulePath` setzen |
| Modul bereits geladen / Type-Data-Fehler | Binärmodul wurde im laufenden Prozess ausgetauscht | neues `pwsh`-Fenster öffnen |
| Anmeldung nicht abgeschlossen | Browserfenster abgebrochen, verdeckt oder Zugriff blockiert | richtiges Tenant-Konto wählen und Browserfenster prüfen |
| Fehlender Scope | Administratoreinwilligung unvollständig | genannten Scope im betroffenen Tenant einwilligen |
| Keine aktive oder aktivierbare Rolle | Konto besitzt die erforderliche Rolle nicht | richtiges Konto verwenden oder Rolle zuweisen |
| PIM-Rolle im Token nicht sichtbar | Token wurde vor der Aktivierung ausgestellt | mit demselben Konto erneut anmelden |
| Rolle läuft in weniger als 15 Minuten ab | Restlaufzeit reicht für die Operation nicht | Rolle manuell erneuern oder `-RenewExpiringRole` bewusst verwenden |
| Member in mehreren Gruppen | Konfiguration ist mehrdeutig | Member genau einer Gruppe zuordnen |
| Offener Request vorhanden | früherer Lauf wurde nicht angenommen oder abgeschlossen | Option `[5]` erneut ausführen und den Pending Request verwenden |
| Option `[6]` zeigt keinen Kandidaten | Beziehung ist nicht sicher Orphan/Empty oder Daten sind unvollständig | Option `[4]`, Diagnose und Inventar prüfen |
| `-Confirm:$false` beendet nichts in `[6]` | beabsichtigte Sicherheitssemantik | interaktiv ohne `-Confirm:$false` starten |
| PATCH gesendet, aber nicht verifiziert | Propagation oder Lesefehler | exakte Relationship-ID im Master prüfen; ggf. Timeout erhöhen |
| Schutz vor Selbstaussperrung | Kandidat trägt die verbleibende delegierte Sitzungsrolle | zuerst alternative Beziehung/Rollendelegation herstellen |
| Symbole erscheinen als Kästchen | Terminalfont unterstützt Zeichen nicht | Cascadia Mono verwenden oder `NO_COLOR=1` setzen |

## Validierungsstatus

### Validierung der sichtbaren Operationen

| Option | Offline validiert | Live validiert | Lieferstatus |
|---|---|---|---|
| `[1]` | Ja | Ja | Verfügbar |
| `[2]` | Ja | Ja | Verfügbar |
| `[3]` | Ja | Ja | Verfügbar |
| `[4]` | Ja | Ja | Verfügbar |
| `[5]` | Ja | Ja | Verfügbar |
| `[6]` | Ja | Nein, kontrollierte Atruvia-Live-Validierung offen | Verfügbar |
| `[7]` | Nicht final | Nein | In Vorbereitung |

### Letzte dokumentierte Offline-Ergebnisse vor Bereinigung des Lieferpakets

| Validierung | Ergebnis |
|---|---|
| Governance-Business-Pester-Suite | 1.444 bestanden, 0 fehlgeschlagen, 1 beabsichtigt übersprungen |
| Toolkit-/Menü-Pester-Suite | 291 bestanden, 0 fehlgeschlagen |
| AzureApiEngine-.NET-Suite | 104 bestanden, 0 fehlgeschlagen |
| PSScriptAnalyzer | 0 Findings |
| AzureApiEngine ZIP gegen entpackten Build | 62/62 Dateien per SHA-256 identisch |
| `git diff --check` | sauber |

Die Pester-Dateien sind keine Laufzeitabhängigkeit und wurden aus dem Atruvia-Lieferpaket entfernt. Sie bleiben über den gepflegten Entwicklungsstand beziehungsweise die Git-Historie verfügbar. Zukünftige Entwicklung soll weiterhin gegen automatisierte Tests validiert werden.

## Live bestätigte Verhaltensweisen

In der Laborumgebung wurden unter anderem bestätigt:

- vollständiges Onboarding eines Members;
- Wiederverwendung einer Einladung;
- Erkennung von `Current`, `Missing`, `Stale`, `Orphan` und `OtherGroup`;
- Erstellung und Annahme von Requests;
- Update einer bestehenden Beziehung auf eine neue Template-Version;
- Update in place mit unveränderter Relationship-ID;
- Wiederverwendung eines gültigen Pending Requests nach Teilabbruch;
- historische angenommene Requests blockieren keine neue erforderliche Beziehung;
- tenant-isolierte Member-Anmeldungen;
- PIM-Aktivierung und erneute Tokenausstellung;
- Verifikation neuer und aktualisierter Beziehungen;
- Legacy-Beendigung zweier Orphan-Beziehungen mit delegiertem Global Administrator.

Option `[6]` besitzt eine neue strengere Sicherheits- und Verifikationslogik. Deren kontrollierte Live-Validierung in der Zielumgebung bleibt offen.

## Bekannte Grenzen und offene Entscheidungen

- Die mitgelieferten Konfigurationen sind Entwicklung oder Integration, nicht Produktion.
- Der `e06`-Stand enthält eine doppelte Gruppenzuordnung und darf nicht operational verwendet werden.
- Die Verwendung des Beta-Fallbacks bei der Request-Erstellung muss mit dem Service Owner abgestimmt bleiben.
- Die zielseitigen PIM-Richtlinien werden nicht vorab ausgelesen. Das Toolkit fordert bei jeder Aktivierung oder
  explizit erlaubten Erneuerung 120 Minuten (`PT2H`) an; eine Ablehnung wird strukturiert ausgegeben und nicht mit einer
  kürzeren oder längeren Dauer wiederholt.
- Delegierte Rollen sind nur zuverlässig nutzbar, wenn die benötigten Rollen-IDs aus Master-Abfragen bekannt und im Token enthalten sind.
- Die Großskalierung über mehrere Hundert Member muss stufenweise hinsichtlich Laufzeit, Throttling, Wiederaufnahme und Authentifizierungsaufwand validiert werden.
- Option `[7]` ist nicht implementiert.
- Die kontrollierte Live-Validierung der sichtbaren Option `[6]` ist offen.
- `Retry-After` wird derzeit nicht ausgewertet; HTTP 502/503/504 werden nicht automatisch wiederholt.

## Historische Kompatibilität

Die historischen direkten `-Action`-Werte bleiben vorübergehend verfügbar. Sie sind nicht mit den sichtbaren Menünummern gleichzusetzen.

| Direkter Wert | Historisches Verhalten |
|---|---|
| `3` | `Get-GovernanceRelationship.ps1` für alle Beziehungen |
| `4` | `Get-GovernanceRelationship.ps1` für einen Member |
| `5` | `Compare-GovernanceRelationship.ps1` im Legacy-Vertrag |
| `6` | `New-GovernanceRelationshipRequest.ps1` |
| `7` | `Approve-GovernanceRelationshipRequest.ps1` |
| `8` | `Find-GovernanceRelationshipCandidate.ps1` |
| `9` | `Remove-GovernanceRelationshipCandidate.ps1 -LegacyCandidateTermination` |
| `10` | `Invoke-GovernanceRelationship.ps1` für einen Member |
| `11` | `Invoke-GovernanceRelationship.ps1` für alle Member |

Besonders wichtig:

- sichtbare Option `[6]` ist nicht historische `-Action 6`;
- sichtbare Option `[7]` ist nicht historische `-Action 7`;
- historische `-Action 9` verwendet weiterhin den Legacy-Terminierungsvertrag;
- Option `[6]` verwendet den strengeren Cleanup-Vertrag mit vollständigem Inventarnachweis und exakter Verifikation.

### Direkteinstiege

| Datei | Verwendung |
|---|---|
| `Start-GovernanceToolkit.ps1` | primärer Atruvia-Operator-Einstieg |
| `Invoke-GovernanceTenantOnboarding.ps1` | fokussierte Option `[1]` |
| `Get-GovernanceTemplate.ps1` | fokussierte Option `[2]` |
| `Get-GovernanceRelationship.ps1` | fokussierte Option `[3]` und Legacy 3/4 |
| `Compare-GovernanceRelationship.ps1` | fokussierte Option `[4]` und Legacy 5 |
| `Update-GovernanceRelationship.ps1` | fokussierte Option `[5]` |
| `Remove-GovernanceRelationshipCandidate.ps1` | fokussierte Option `[6]`; mit Schalter Legacy 9 |
| `Invoke-GovernanceRelationship.ps1` | breiter Legacy-End-to-End-Ablauf |
| `Invoke-GovernanceHandshake.ps1` | ursprünglicher Kompatibilitätseinstieg |

## Lieferumfang

Der vollständige Lieferumfang, die Shared Modules, die Konfigurationen, die AzureApiEngine-Dateien, entfernte Entwicklungstests und offene Release-Gates stehen in:

- [ATRUVIA-FILE-AUDIT.md](./ATRUVIA-FILE-AUDIT.md)

Wesentliche Laufzeitkomponenten:

```text
Start-GovernanceToolkit.ps1
fokussierte Top-Level-Skripte
GovernanceToolkit\*.ps1
AzureApiEngine\
gewählte governanceRelationships.json
README.md
ATRUVIA-FILE-AUDIT.md
```

Die Modul-Ladereihenfolge ist:

```text
Diagnostics.ps1
-> Console.ps1
-> Engine.ps1
-> Authentication.ps1
-> Pim.ps1
-> Templates.ps1
-> Relationships.ps1
-> Termination.ps1
```

## Vor produktiver Übergabe

1. Atruvia-Konfigurationsdatei auswählen und fachlich prüfen.
2. Doppelte Gruppenzuordnung im historischen `e06`-Stand korrigieren oder den Stand aus dem Paket entfernen.
3. Entscheiden, ob die `6hys28`-Laborkonfiguration in der Übergabe verbleibt.
4. Den gelieferten AzureApiEngine-Build und die optionale ZIP-Kopie freigeben.
5. Eine kontrollierte Validierung mit den tatsächlichen Atruvia-Tenants, Rollen, Scopes und Graph-Datenformen durchführen.
6. Option `[6]` zunächst mit `-WhatIf` und anschließend mit einem eindeutig bestätigten Testkandidaten validieren.
7. Option `[7]` weiterhin als nicht implementiert behandeln.

## Hilfe

Die comment-based Help der jeweiligen fokussierten Skripte ist die maßgebliche Parameterreferenz.

Beispiele:

```text
Get-Help .\governanceRelationships\Start-GovernanceToolkit.ps1 -Full
Get-Help .\governanceRelationships\Update-GovernanceRelationship.ps1 -Full
Get-Help .\governanceRelationships\Remove-GovernanceRelationshipCandidate.ps1 -Full
```
