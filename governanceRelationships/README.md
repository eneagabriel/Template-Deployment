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

Das Hauptmenü ist kompakt: je Kategorie eine Überschrift und je Operation eine Zeile.

```text
TOOLKIT FÜR GOVERNANCE-BEZIEHUNGEN
----------------------------------
Master: <master>.onmicrosoft.com | Member: 7
Konto: <konto> | Rolle: Tenant Governance Administrator (aktiviert 08:00–10:00 Uhr)

ONBOARDING
[1] Member onboarden

ERMITTLUNG
[2] Templates anzeigen
[3] Beziehungen anzeigen

BEZIEHUNGSPFLEGE
[4] Beziehungen vergleichen
[5] Beziehungen aktualisieren

BEREINIGUNG
[6] Verwaiste/leere Beziehungen beenden
[7] Beziehungen gezielt beenden (In Vorbereitung)

[Q] Beenden | [?] Hilfe
```

Mit `?` zeigt das Toolkit die Hilfe mit den vollständigen Funktionsnamen und Beschreibungen aller Operationen und fragt danach erneut.

Das Menü ist die maßgebliche Liste der verfügbaren Operationen. `[1]` bis `[6]` sind implementiert und
verfügbar; `[7]` ist als "In Vorbereitung" gekennzeichnet und führt keine Fachoperation aus.

Der breite End-to-End-Ablauf (Onboarding und Reconciliation in einem Lauf) ist bewusst **kein** Menüpunkt. Er
wird direkt über `Invoke-GovernanceRelationship.ps1` gestartet und ist im Abschnitt
[End-to-End-Ablauf (Onboarding und Reconciliation)](#end-to-end-ablauf-onboarding-und-reconciliation)
beschrieben. Für den Alltag sind die fokussierten Menüpunkte der vorgesehene Weg: `[1]` für das Onboarding
noch nicht verwalteter Member, `[5]` für fehlende und veraltete Beziehungen und `[6]` für verwaiste und leere
Beziehungen.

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

Der entpackte Ordner `AzureApiEngine` ist eine Laufzeitabhängigkeit und muss erhalten bleiben.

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
- `tenantId` und `governanceTenantId` dürfen leer sein; die IDs werden zur Laufzeit aufgelöst und je Toolkit-Sitzung zwischengespeichert.
- Für Produktion wird das Hinterlegen von `tenantId` empfohlen. Die OpenID-Auflösung von FQDNs ist bei großen Member-Beständen der Engpass.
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

Liest die Governance Policy Templates im Master und zeigt sie mit Rollen- und Anwendungszuweisungen an. Der Menüpunkt zeigt das vollständige Template-Inventar. Der direkte Skriptaufruf zeigt wie bisher standardmäßig nur die verwalteten Templates.

### Template-Zustände

Jedes gelesene Template erhält genau einen globalen Zustand. Die Rangfolge lautet:

| Zustand | Bedeutung |
|---|---|
| `UnknownTemplateData` | das Template liefert keine nutzbare Template-ID |
| `DefaultTemplate` | Systemtemplate `default` |
| `MalformedManagedTemplate` | Name nach der Konvention, aber ungültige Template-ID |
| `ManagedTemplate` | Name `<Bnk\|Atr\|Rss>-Tier<n>-<nn>` mit gültiger Template-ID |
| `UntrackedTemplate` | alles andere, zum Beispiel von Hand angelegte Templates |

Ein Orphan ist niemals ein Template-Zustand.

### Template-Klassifikation und Wartungszulässigkeit

Die Namenskonvention bestimmt ausschließlich die **Template-Klassifikation**. Sie bestimmt nicht, ob eine bereits
bestehende Governance-Beziehung gewartet werden darf. Beide Fragen sind getrennt:

| Frage | Grundlage |
|---|---|
| Wie ist ein Template klassifiziert? | Anzeigename gegen `<Bnk\|Atr\|Rss>-Tier<n>-<nn>` und Gültigkeit der Template-ID |
| Darf eine bestehende Beziehung gewartet werden? | stabile IDs, konfigurierte Member-Identität, vollständiges Inventar, Versionen und Sicherheitsbedingungen |

Die gemeinsame, rein lesende Prüffunktion `Test-GovernanceRelationshipMaintenanceEligibility` bewertet eine bereits
bestehende Beziehung ausschließlich über `GoverningTenantId`, `GovernedTenantId`, `RelationshipId` und
`PolicyTemplateId`. Template-Anzeigename, Präfix, Tier-Nummer, Namensmuster und `TemplateManagementState` entscheiden
nie über die Zulässigkeit; der `TemplateManagementState` wird nur als informative Metadaten zurückgegeben.

Das Ergebnis trägt `RelationshipId`, `GovernedTenantId`, `GoverningTenantId`, `PolicyTemplateId`,
`TemplateManagementState`, `RelationshipVersion`, `CurrentTemplateVersion`, `MaintenanceEligible`, `MaintenanceState`,
`BlockingReasons`, `BlockingReasonCodes` und `RelationshipStateHint`. `MaintenanceState` ist `Current`, `Stale` oder
`Blocked`.

Zulässig ist eine Beziehung nur, wenn der Member konfiguriert und eindeutig aufgelöst ist, die Beziehung zu diesem
Member und zum erwarteten Master gehört, aktiv und nicht automatisch erzeugt ist, `RelationshipId` und
`PolicyTemplateId` gültig sind, das referenzierte Template im vollständigen Master-Inventar exakt übereinstimmend
vorhanden ist, beide Versionen lesbar sind und keine doppelte aktive Beziehung zur selben Template-ID besteht.
`Current` bedeutet gleiche Version, `Stale` eine ältere Snapshot-Version. Eine höhere Beziehungsversion als die aktuelle
Template-Version ist eine Inkonsistenz und wird nie als `Stale` gewertet.

Eine bestehende Beziehung zu einem `UntrackedTemplate` kann damit `Current` oder `Stale` und wartungszulässig sein. Eine
fehlende Vorlage bleibt ein Orphan-Kandidat des bestehenden Vergleichsmodells und wird nie automatisch als
wartungszulässig eingestuft. Ein unvollständiges Inventar blockiert die Bewertung.

Die Funktion entdeckt keine fehlenden Beziehungen, erzeugt keine Bereitstellungskandidaten, legt keine Requests an und
verändert keine Beziehung. Sie ist in diesem Stand ausschließlich in die **lesende** Bewertung von Option `[4]`
eingebunden: Dort wird jede bestehende Beziehung eines konfigurierten Members bewertet, unabhängig davon, ob ihr
Template nachverfolgt ist. Option `[5]` plant und führt unverändert aus, und Option `[6]` ermittelt, bestätigt und
beendet unverändert. Nicht verwaltete Templates werden nicht automatisch bereitgestellt.

#### Drift-Erkennung für nicht nachverfolgte Templates

Option `[4]` bewertet eine bestehende Beziehung zu einem `UntrackedTemplate` über dieselbe Zulässigkeitsprüfung wie eine
verwaltete Beziehung. Das Ergebnis ist `Current` oder `Stale` und wird in den Zählern `Current` beziehungsweise `Stale`
geführt. Eine solche Beziehung erscheint **nie** als `OtherGroup` und **nie** als `Orphan`; `OtherGroup` bleibt einem
vorhandenen verwalteten Template einer anderen konfigurierten Tenant-Gruppe vorbehalten, `Orphan` einer im vollständigen
Master-Inventar tatsächlich fehlenden Vorlage. Für ein nicht nachverfolgtes Template ohne Beziehung wird **kein**
`Missing` erfunden.

Die Bewertung ist rein lesend und verwendet ausschließlich den bereits gelesenen Bestand:

- vollständiger Template-Bestand aus dem gemeinsamen Inventarabruf, inklusive `Version` und `TemplateManagementState`;
- vollständige Beziehungsliste des Masters für die Duplikaterkennung;
- konfigurierte und aufgelöste Member-Identität.

Ist eines dieser Elemente unvollständig, blockiert die Prüfung die Bewertung, statt eine Zulässigkeit abzuleiten. Eine
doppelte aktive Beziehung, eine höhere Beziehungsversion als die Template-Version, eine mehrdeutige Member-Konfiguration
oder eine nicht aufgelöste Member-Identität führen zu `DataUnavailable` mit strukturierten Blockgründen.

Option `[5]` führt eine Aktualisierung eines nicht nachverfolgten Templates über **denselben** kontrollierten
Wartungslebenszyklus aus wie eine verwaltete Beziehung. Maßgeblich sind ausschließlich die exakten Identitäten und
Versionen: Member-Tenant-ID, Master-Tenant-ID, `RelationshipId`, `PolicyTemplateId`, Beziehungs-Snapshot-Version und
Zielversion. Der Template-Anzeigename, ein Bnk/Atr/Rss-Präfix, die Tier-Nummer und der `TemplateManagementState`
entscheiden nie über die Ausführbarkeit.

Ein nicht nachverfolgtes Template **ohne** bestehende aktive Beziehung wird nie automatisch bereitgestellt: Es entsteht
kein `Missing`, kein Plan-Item, kein Governance Request und keine Member-Anmeldung. Das Anlegen neuer Beziehungen aus
nicht verwalteten Templates bleibt dem späteren Bereitstellungsablauf der Option `[2]` vorbehalten.

In `[D] Ausgabedetails` erscheinen je Bewertung `Template-Klassifikation`, bei nicht nachverfolgten Templates zusätzlich
`Wartungszulässig` und `Ausführung über [5]: Gleicher Wartungslebenszyklus` sowie die strukturierten
Zulässigkeitsgründe.

### Eigenschaften von Option [2]

- reine Master-Operation;
- vollständige Pagination mit Wiederholungsschutz für den nextLink;
- ein gemeinsamer Live-Inventarabruf; die Konfiguration ist Verwaltungsumfang, kein Sichtbarkeitsfilter und entfernt kein Template;
- der Menüpunkt zeigt die Abschnitte `VERWALTET (Bnk/Atr/Rss)`, `NICHT NACHVERFOLGT`, `SYSTEM (default)` und `FEHLERHAFTE DATEN` sowie Zähler je Zustand;
- der direkte Aufruf liefert standardmäßig nur verwaltete Templates (`-TemplateScope Managed`); `-TemplateScope All` liefert das vollständige Inventar;
- bei `-Prefix` oder `-GovernedTenantFqdn` und im Umfang `Managed` wird ausgewiesen, wie viele Templates nicht angezeigt wurden, aufgeteilt nach Zustand;
- die Statistik von `Get-ManagedTemplate` zählt Templates anderer Gruppen (`OtherGroup`) und nicht nachverfolgte Templates (`UntrackedTemplate`) getrennt;
- zusätzliche Ergebnisfelder `TemplateManagementState`, `ManagedPrefix` und `ManagedGroup`; `OriginalObject` bleibt erhalten;
- keine Member-Anmeldung;
- keine Graph-Schreiboperation;
- fehlende oder ungültige Assignment-Daten werden als nicht verfügbar behandelt, nicht als leere Liste.

### Konsolendarstellung von Option [2]

Die Normalansicht ist eine kompakte, nicht interaktive Liste. Je Template erscheint genau eine Zeile mit Name, Version, Rollen- und Anwendungsanzahl. Die Inventarliste selbst bleibt unnummeriert und enthält keine Auswahl. Fehlerhafte oder nicht nachverfolgte Templates erhalten einen kurzen Warnhinweis mit Template-ID und Grund. Nicht verfügbare Zuweisungsdaten werden als `Rollen: Nicht verfügbar` beziehungsweise `Apps: Nicht verfügbar` ausgewiesen, niemals als Null.

Die Inventarzeile nennt immer die Gesamtzahl sowie die Zähler `Verwaltet`, `Nicht nachverfolgt` und `System`. Die Fehlerzähler `Fehlerhafte Daten, verwaltet` und `Fehlerhafte Daten, unbekannt` erscheinen ausschließlich dann, wenn ihr Wert größer als null ist; die vollständige Statistik bleibt in den Ergebnisobjekten unverändert erhalten. Der Abschnitt `FEHLERHAFTE DATEN` mit Identität und Grund erscheint unabhängig davon, sobald fehlerhafte Templates vorliegen.

Mit `-Diagnostic` erscheint zusätzlich die technische Ausführungsspur (Authentifizierung, Tokenprüfung, PIM, Graph-Aufrufe, Phasen). Die vollständigen Template-Details mit Template-ID, Beschreibung, Version, Tier, Part, Rollen- und Gruppenzuweisungen, Anwendungs- und Service-Principal-IDs, Berechtigungsnamen, -IDs und -Typen, Verfügbarkeitsflags und Klassifizierungsdiagnostik bleiben in den strukturierten Ergebnisobjekten und in der Logdatei erhalten und erscheinen im interaktiven Betrieb über `[D] Ausgabedetails` im Abschlussblock. Die strukturierten Ergebnisobjekte bleiben in beiden Ansichten unverändert.

Der direkte Aufruf `Get-GovernanceTemplate.ps1` ohne `-TemplateScope` liefert wie bisher nur die verwalteten Templates; `-TemplateScope All` liefert das vollständige Inventar. `-Prefix`, `-GovernedTenantFqdn` und `-Diagnostic` bleiben unverändert.

#### Kompaktnavigation ohne Abschlussblock

Die erfolgreiche, rein lesende Inventaroperation `[2]` zeigt ihre vollständige Ausgabe und danach unmittelbar die Navigation. Ein zusätzlicher Block `AUSGABE ABGESCHLOSSEN` mit `Vorgang`, `Ergebnis` und denselben Zählern entfällt, weil das Inventar diese Angaben bereits enthält:

```text
TEMPLATE-INVENTAR
-----------------
Templates: 7 | Verwaltet: 3 | Nicht nachverfolgt: 3 | System: 1

VERWALTET (Bnk/Atr/Rss)
=======================
Bnk-Tier0-01 | v4 | Rollen: 4 | Apps: 1
Bnk-Tier1-01 | v2 | Rollen: 2 | Apps: 0
Bnk-Tier3-01 | v1 | Rollen: 1 | Apps: 0

NICHT NACHVERFOLGT
==================
App-Tier1-Demo-AppTemplate-01 | v2 | Rollen: 0 | Apps: 1
LAB-DirectoryReaders | v1 | Rollen: 1 | Apps: 0
Nikita´s App | v1 | Rollen: 0 | Apps: 1

SYSTEM (default)
================
Default | v5 | Rollen: 1 | Apps: 0

[B] Nicht nachverfolgte Templates bereitstellen
[D] Ausgabedetails
[H] Hauptmenü
```

Genau eine Leerzeile trennt die Inventarausgabe von der Navigation; zwischen den Navigationsoptionen steht keine Leerzeile. `[B]` erscheint ausschließlich dann, wenn mindestens ein auswählbares nicht nachverfolgtes Template vorhanden ist. Liegt keines vor, zeigt die Navigation nur `[D] Ausgabedetails` und `[H] Hauptmenü`, und `B` wird als ungültige Eingabe abgewiesen:

```text
SYSTEM (default)
================
Default | v5 | Rollen: 1 | Apps: 0

[D] Ausgabedetails
[H] Hauptmenü
```

Dieselbe Kompaktnavigation gilt für die erfolgreiche Beziehungsinventur `[3]`; dort entfallen `AUSGABE ABGESCHLOSSEN`, `Vorgang: Governance-Beziehungen anzeigen`, `Ergebnis: Erfolgreich` und `Beziehungen gefunden: …`. Die Beziehungszähler, der Umfang, der Statusfilter, die konfigurierten und nicht konfigurierten Tenants, die Beziehungs-IDs sowie Template-Namen und -Versionen bleiben unverändert im Inventar sichtbar. `[3]` bietet ausschließlich `[D] Ausgabedetails` und `[H] Hauptmenü` an.

Die Optionen `[1]`, `[4]`, `[5]` und `[6]` behalten ihren Abschlussblock unverändert. Option `[7]` bleibt „In Vorbereitung".

`[D]` öffnet weiterhin die vollständigen Ausgabedetails aus dem bereits ermittelten Ergebnis; es entsteht kein zusätzlicher Graph-Aufruf. `[Z]` kehrt aus den Details zur Kompaktübersicht zurück (`[Z] Zurück zur Übersicht`), `[H]` zum Hauptmenü.

Fehler und unvollständige Inventare behalten ihre Meldungen und Diagnosen. Der Abschlussblock entfällt ausschließlich bei erfolgreich abgeschlossenen Inventaroperationen; ein fehlgeschlagener oder unvollständiger Lesevorgang zeigt weiterhin seinen tatsächlichen Status und behauptet nie ein vollständiges Inventar. Ein erfolgreich gelesenes, aber leeres Inventar ist kein Fehler und zeigt `Templates: 0` beziehungsweise `Beziehungen: 0` mit dem Hinweis, dass keine Einträge vorhanden sind.

#### `[B] Nicht nachverfolgte Templates bereitstellen`

`[B]` erscheint ausschließlich bei Option `[2]` und nur dann, wenn das Inventar mindestens ein auswählbares nicht nachverfolgtes Template enthält; die Optionen `[1]`, `[3]`, `[4]`, `[5]` und `[6]` bieten `[B]` nicht an. Die Auswahlbarkeit wird über die bestehende Funktion `Get-GovernanceTemplateDeploymentCandidate` bestimmt — dieselbe Prüfung, die auch der Auswahlbildschirm verwendet. Ein Template ist nur auswählbar, wenn `TemplateManagementState = UntrackedTemplate` gilt, die Template-ID gültig und eindeutig ist, die Version lesbar ist und die erforderlichen Zuweisungsdaten verfügbar sind. Bei einem unvollständigen Inventar wird `[B]` nicht angeboten; die vorhandene Warnung bleibt sichtbar. Die Aktion öffnet eine rein lesende Auswahl nicht nachverfolgter Templates:

```text
TEMPLATE BEREITSTELLEN
----------------------
NICHT NACHVERFOLGTE TEMPLATES
[1] App-Tier1-Demo-AppTemplate-01 | v2
    Rollen: Keine
    Anwendung: Demo-AppTemplate-01
    Berechtigungen:
      User.Read
      Directory.Read.All
      Group.Read.All
[2] LAB-DirectoryReaders          | v1
    Rolle: Directory Readers
    Gruppe: LAB-GOV-DirectoryReaders
    Anwendungen: Keine
[3] Nikita´s App                  | v1
    Rollen: Keine
    Anwendung: Nikita App Registration
    Berechtigungen:
      email
      offline_access
      openid
      User.Read
      AccessReview.Read.All
      AccessReview.ReadWrite.Membership
NICHT AUSWÄHLBAR
Kaputtes Template | Rollen- oder Anwendungszuweisungen sind nicht verfügbar.
[H] Zurück
```

Unter jedem auswählbaren Eintrag zeigt das Toolkit den lesbaren Inhalt des Templates, damit die Auswahl ohne Wechsel in die Ausgabedetails möglich ist. Die Darstellung wird von `Write-GovernanceTemplateDeploymentContent` erzeugt und verwendet ausschließlich die bereits gelesenen Zuweisungsdaten des Inventars:

- **Rollen** — `Rolle: <Name>` mit der zugehörigen Gruppe als `Gruppe: <Name>`. Bei mehreren Rollen erscheint `Rollen:` mit je einer eingerückten Zeile pro Rolle und einer weiter eingerückten Gruppenzeile. Ohne Rollenzuweisungen steht `Rollen: Keine`; sind die Rollendaten nicht lesbar, steht `Rollen: Nicht verfügbar`.
- **Anwendungen** — `Anwendung: <Name>` bei genau einer Anwendung, sonst `Anwendungen:` mit je einer eingerückten Zeile pro Anwendung. Ohne Anwendungen steht `Anwendungen: Keine`; sind die Anwendungsdaten nicht lesbar, steht `Anwendungen: Nicht verfügbar`.
- **Berechtigungen** — bei genau einer Anwendung `Berechtigungen:` mit den eingerückten Berechtigungsnamen, bei mehreren Anwendungen je ein Block `Berechtigungen (<Anwendung>):`. Doppelte Berechtigungsnamen werden je Anwendung ohne Beachtung der Groß-/Kleinschreibung zusammengefasst. Berechtigungen ohne lesbaren Namen werden nicht einzeln aufgelistet, sondern als `N <Anzahl> Berechtigung(en) ohne lesbaren Namen` zusammengefasst.

Technische Kennungen wie Template-ID, Anwendungs-ID, Service-Principal-ID und Berechtigungs-ID erscheinen bewusst nicht in der Auswahl; sie bleiben über `[D] Ausgabedetails` verfügbar. Zwischen zwei Templates steht genau eine Leerzeile.

Auswählbar sind ausschließlich Einträge mit `TemplateManagementState = UntrackedTemplate`, gültiger Template-ID, lesbarer Version und verfügbaren Rollen- und Anwendungszuweisungen. `DefaultTemplate`, `MalformedManagedTemplate`, `UnknownTemplateData`, verwaltete Templates sowie Einträge mit ungültiger ID, unlesbarer Version, fehlenden Zuweisungen oder doppelter ID erscheinen im Abschnitt `NICHT AUSWÄHLBAR` mit einem knappen Grund und erhalten keine Nummer. Es wird kein Eintrag stillschweigend entfernt. Für nicht auswählbare Einträge wird kein Inhalt gerendert, weil ihre Zuweisungsdaten per Definition nicht belastbar sind.

Eine gültige Nummer wird über die exakte Template-ID aufgelöst, nie über den Anzeigenamen, weil Template-Namen nicht eindeutig sein müssen. Nach einer gültigen Auswahl folgt **unmittelbar** der Bereitstellungsumfang; es entsteht kein Zwischenbildschirm `TEMPLATE AUSGEWÄHLT` und keine zusätzliche Bestätigung. Die gewählte Template-Identität bleibt dabei intern über die exakte `TemplateId` erhalten.

#### Bereitstellungsumfang: Member-FQDN oder Tenant-Gruppe

Der Umfang wird direkt nach der Template-Auswahl angeboten. Es wird nie automatisch ein Umfang gewählt:

```text
BEREITSTELLUNGSUMFANG
---------------------
Template: App-Tier1-Demo-AppTemplate-01 | v2

[1] Einen bestimmten Member eingeben
[2] Bank Tenant-Gruppe
[3] Inhouse Tenant-Gruppe
[4] Resource Tenant-Gruppe
[H] Zurück zur Template-Auswahl
```

Die drei Gruppenzeilen folgen ausschließlich dem vorhandenen Konfigurationsmodell `$script:TenantGroupPrefixes`: `[2]` entspricht `tenantGroupBank`, `[3]` `tenantGroupInhouse` und `[4]` `tenantGroupResource`. Es ist keine Gruppenzugehörigkeit fest verdrahtet. Fehlt eine Gruppe in der aktuellen Konfiguration, bleibt ihre Zeile sichtbar und wird ausdrücklich als `| nicht verfügbar` gekennzeichnet; es wird keine Gruppenzugehörigkeit erfunden. Die Auswahl einer Gruppe löst diese **direkt** auf — ein zweiter Gruppenbildschirm `TENANT-GRUPPE AUSWÄHLEN` existiert nicht mehr.

##### Member-FQDN-Eingabe

`[1]` öffnet die Eingabe eines konfigurierten Member-FQDN:

```text
ZIEL-MEMBER
-----------
Konfigurierten Member-FQDN eingeben; [H] kehrt zum Bereitstellungsumfang zurück.
? Member-FQDN eingeben:
```

Die Eingabe wird getrimmt und ausschließlich gegen die konfigurierten Member-FQDNs verglichen, ohne Beachtung der Groß-/Kleinschreibung. Zurückgewiesen werden leere Eingaben, syntaktisch ungültige Werte, freie Tenant-IDs, unbekannte FQDNs und mehrdeutige Treffer. Ein Anzeigename ist kein Ersatz für den FQDN. Jede Zurückweisung nennt einen knappen Grund und wiederholt die Eingabe; `H` und eine leere Eingabe wählen nichts aus.

Der eingegebene FQDN ist **ausschließlich ein Suchwert**. Die Zielidentität ist immer die kanonische `MemberTenantId` des genau einen aufgelösten konfigurierten Members; der FQDN wird nie als Zielidentität an den Planer übergeben.

##### Kanonische Tenant-ID-Auflösung

Die Zielauswahl verwendet die vorhandene Identitätsauflösung des Toolkits; es entsteht kein zweiter FQDN-Resolver und kein zweiter Konfigurationsparser. `Resolve-GovernanceTemplateDeploymentMemberIdentity` übernimmt die Member-Metadaten des strikten Loaders `Get-GovernanceStrictConfiguredMember` und ergänzt ausschließlich **fehlende** Tenant-IDs über `Resolve-GovernanceTenantId`. Eine bereits konfigurierte Tenant-ID bleibt unverändert und wird nie überschrieben. Der Resolver arbeitet mit dem sitzungsweiten Zwischenspeicher `Get-GovernanceTenantIdResolutionCache`, sodass jeder FQDN höchstens einmal über den öffentlichen OpenID-Metadatenendpunkt aufgelöst wird. Mehrdeutige Member werden nicht aufgelöst; sie behalten ihre leere ID und werden mit ihrem Konfigurationsgrund ausgeschlossen. Nicht auflösbare FQDNs bleiben mit leerer Tenant-ID erhalten und brechen nichts ab.

##### Autoritative Onboarding-Verifikation

Der Onboarding-Zustand stammt aus derselben Regel, die Option [1] über `Get-GovernanceOnboardingMemberState` anwendet: **mindestens eine aktive Governance-Beziehung, zugeordnet über die kanonische `governedTenantId`, gilt als `AlreadyOnboarded`**; ohne aktive Beziehung ist der Member `NotOnboarded`. `Get-GovernanceTemplateDeploymentOnboardingState` wendet diese Regel auf den vollständigen Master001-Beziehungsbestand an. Der Bestand wird über `Get-GovernanceMasterRelationshipInventory` bei der ersten Zielauswahl genau einmal über die bestehende Master001-Sitzung und den bestehenden Graph-Wrapper gelesen und danach aus dem Sitzungszwischenspeicher bedient. Dadurch ist **kein vorheriger Lauf von Option [1] nötig**, es entsteht höchstens eine zusätzliche Graph-Leseoperation je Toolkit-Sitzung, und es werden weder Member angemeldet noch PIM-Rollen aktiviert noch neue Berechtigungsumfänge benötigt. Fehlt der Beziehungsbestand insgesamt, bleibt der Zustand `OnboardingStateUnverified`; es wird nie behauptet, ein Member sei onboardet. Eine ausdrücklich eingegebene FQDN-Eingabe umgeht diese Prüfung nicht.

##### Prüfreihenfolge und Ausschlussgründe

Bereitstellungsfähig ist ein Member nur, wenn **alle** Bedingungen in dieser Reihenfolge erfüllt sind:

1. Der Member existiert in der Konfiguration.
2. Die Konfiguration ist eindeutig (`ConfigurationState = Configured`, `ConfigurationResolved = $true`).
3. Die Member-Tenant-ID ist aufgelöst und gültig (Format D).
4. Die Tenant-ID ist nicht unter zwei FQDNs konfiguriert.
5. Der Member gehört zur gewählten Tenant-Gruppe.
6. Der autoritative Onboarding-Zustand ist `AlreadyOnboarded`.

Die erste blockierende Bedingung bestimmt den primären Ausschlussgrund. Eine gültige Tenant-ID wird **nie** als fehlend gemeldet, nur weil der Onboarding-Zustand nicht verfügbar ist.

Ausschlussgründe: `MemberConfigurationAmbiguous`, `MemberIdentityUnresolved`, `MemberNotOnboarded`, `OnboardingStateUnverified`. Kein Member wird stillschweigend entfernt.

Der Zielvertrag bleibt intern vollständig erhalten: `TemplateId`, `TemplateVersion`, `TemplateManagementState`, `DeploymentScope`, `SelectedTenantGroup`, `TargetMemberTenantIds`, `EligibleMembers`, `ExcludedMembers` und `ExclusionReasons`. Er wird nicht mehr als eigener Bildschirm angezeigt; die Zielinformation erscheint direkt im AKTUALISIERUNGSPLAN.

Eine leere Gruppe oder eine Gruppe, in der alle Member ausgeschlossen sind, liefert eine leere Zielliste. Der Plan zeigt dann den tatsächlichen Zustand mit den Ausschlussgründen und bietet kein `[F]` an. Es wird nie automatisch auf eine andere Gruppe gewechselt.

Die gewählte Tenant-Gruppe ist ausschließlich ein ausdrückliches Bereitstellungsziel des Operators. Sie benennt das Template nicht um, ändert `TemplateManagementState` nicht, weist das Template der Gruppe nicht dauerhaft zu und beeinflusst keine späteren Bereitstellungen.

Der Zielauswahlvertrag ist flüchtig und wird nicht persistiert: `TemplateId`, `TemplateVersion`, `TemplateManagementState`, `DeploymentScope` (`SingleMember` oder `TenantGroup`), `SelectedTenantGroup`, `TargetMemberTenantIds`, `EligibleMembers`, `ExcludedMembers` und `ExclusionReasons`. Die Ziel-Tenant-IDs sind exakt, duplikatfrei und in Konfigurationsreihenfolge; sie enthalten keine ausgeschlossenen oder unverifizierten Member.

Die Zielauswahl selbst ist **rein lesend**: keine Member-Anmeldung, keine PIM-Aktivierung, kein Governance Request, keine Beziehung und keine Änderung an `governanceRelationships.json`. Der einzige mögliche Graph-Aufruf ist die einmalige paginierte Leseoperation des vollständigen Master001-Beziehungsbestands über die bestehende Master001-Sitzung; sie entsteht erst beim Öffnen des Bereitstellungsumfangs und wird je Toolkit-Sitzung aus dem Zwischenspeicher bedient. Dieser Zwischenspeicher autorisiert keine Bereitstellung; der Plan liest den Bestand anschließend frisch.

Nach einer gültigen Zielauswahl erzeugt das Toolkit den AKTUALISIERUNGSPLAN **automatisch** und zeigt ihn unmittelbar an. Es gibt keinen Zwischenbildschirm, keinen zweiten Plan und keine ausdrückliche Planaktion mehr.

#### Kontrollierte Bereitstellung: Plan, Bestätigung und Ausführung

Der Plan wird ohne zusätzliche Aktion erzeugt. Er liest den vollständigen Master001-Beziehungsbestand **frisch** über die bestehende Master001-Sitzung; der Sitzungszwischenspeicher der Zielauswahl autorisiert keine Bereitstellung. Anschließend prüft `Get-GovernanceDeploymentTemplateState` das ausgewählte Template erneut: exakte Template-ID, aktuelle Version, Zuweisungsverfügbarkeit, Leerheit und Klassifikation `UntrackedTemplate`. Ein Systemtemplate, ein fehlerhaftes oder unbekanntes Template, ein leeres Template, eine unlesbare Version, fehlende Zuweisungsdaten, ein unvollständiges Inventar und eine geänderte Version blockieren die Bereitstellung. Eine geänderte Version wird nie stillschweigend durch die alte ersetzt; der Operator muss neu auswählen.


`New-GovernanceDeploymentPlan` bewertet je ausgewähltem Member genau das ausgewählte Template und verwendet dafür dieselben Bausteine wie Option [4] und [5] (Beziehungsprüfung, Request-Zustand, Versionsvergleich). Es entsteht **kein zweiter Request-Lebenszyklus**. Der Plan ist auf die ausdrücklich ausgewählten `TargetMemberTenantIds` begrenzt: neu konfigurierte Member werden nie ergänzt, Member anderer Tenant-Gruppen nie aufgenommen, und je Member bleibt ausschließlich das ausgewählte Template übrig. Ein Member, der nicht mehr konfiguriert ist, nicht mehr zur ausgewählten Gruppe gehört oder dessen Tenant-ID nicht mehr eindeutig ist, wird mit seinem tatsächlichen Grund ausgeschlossen.

Der Plan wird **einmal** angezeigt: als vorhandener `AKTUALISIERUNGSPLAN` der gemeinsamen Ausführungsfunktion. Es gibt keinen zweiten Plan und keine zweite Bestätigung.

```text
AKTUALISIERUNGSPLAN
-------------------
Ausgewählte Member: 2 | Betroffene Member: 2 | Updates erforderlich: 2 | Bereits ausstehend: 0
Neu anzulegende Requests: 2 | Blockierte Member: 0 | Blockierte Elemente: 0

[1] Member002 | m365x61557987.onmicrosoft.com
    Missing: 1 | Stale: 0 | Pending: 0 | Blockiert: 0
    [1.1] App-Tier1-Demo-AppTemplate-01
          Zustand:          Missing
          Version:          Keine aktive Beziehung -> 2
          Requestzustand:   None
          Aktion:           Request neu erforderlich

[2] Member001 | m365b494960.onmicrosoft.com
    Missing: 1 | Stale: 0 | Pending: 0 | Blockiert: 0
    [2.1] App-Tier1-Demo-AppTemplate-01
          Zustand:          Missing
          Version:          Keine aktive Beziehung -> 2
          Requestzustand:   None
          Aktion:           Request neu erforderlich

PLAN BESTÄTIGEN
---------------
[F] Fortfahren
[A] Abbrechen
```

Der Plan zeigt je Member die konfigurierte Identität, die Zähler und jedes Item mit Zustand, Versionsübergang, Requestzustand und Aktion. Blockierte und ausgeschlossene Elemente behalten ihren tatsächlichen Grund; eine leere Member-Identität wird nie ausgegeben. Nullzähler werden ausgeblendet.

Genau eine Bestätigung autorisiert die Ausführung:

```text
[F] Fortfahren
[A] Abbrechen
```

Nur ein ausdrückliches `F`/`f` autorisiert die Ausführung. Eine leere Eingabe, `Enter`, `H`, `Z` und jede ungültige Eingabe bestätigen **nie** und werden wiederholt. `[A]` bricht ab, ohne einen Graph-Schreibzugriff, ohne Member-Anmeldung und ohne PIM-Aktivierung; die rein lesenden Befunde des Plans bleiben erhalten. Ohne ausführbare Aktion wird keine Bestätigung angeboten; der Ablauf endet sicher. Bei einem blockierten Plan erscheint ebenfalls keine Bestätigung.

Nach der Bestätigung zeigt das Toolkit `BEREITSTELLUNG` und führt die bestätigten Aktionen aus. Die Request-Erstellung läuft innerhalb der bereits authentifizierten Master001-Sitzung; die Member-Annahme läuft in der jeweiligen Member-Sitzung; die abschließende Verifikation läuft wieder im Master. Es entsteht keine neue Sitzung, keine erneute Anmeldung und keine erneute PIM-Aktivierung.
Nach der Bestätigung revalidiert `Invoke-GovernanceTemplateDeployment` unmittelbar vor der Mutation Template-Version, Member-Identität, Gruppenzugehörigkeit und den frischen Beziehungsbestand. Weicht der Zustand vom bestätigten Plan ab, wird genau dieser Member blockiert und mit Grund gemeldet; der bestätigte Umfang wird nie erweitert und kein Member stillschweigend zu einer ausführbaren Aktion. Die eigentliche Ausführung übergibt den Plan an `Invoke-GovernanceMaintenanceUpdateExecution` — dieselbe Funktion, die Option [5] verwendet. Damit gelten unverändert: Request-Erstellung, Wiederverwendung genau eines gültigen Pending Requests, Member-Anmeldung nur für betroffene Member, ausdrückliche Request-Annahme mit ID-Allow-list, Tenant-Isolation, GDAP, PIM mit festen PT2H, Master-Verifikation mit Propagationsfenster, In-Place-Update- und Ersetzungs-Erkennung sowie Teilfortschritt und Rerun-Sicherheit.

Während der Ausführung zeigt das Toolkit den tatsächlichen Fortschritt je Member. Es wird kein Fortschritt simuliert und keine Aktion behauptet, die nicht stattgefunden hat:

```text
BEREITSTELLUNG
--------------
Member002 | m365x61557987.onmicrosoft.com

Governance Request erstellen...
Request erstellt: 00000000-0000-0000-0000-0000000000e1

Member-Anmeldung erforderlich.
Request zur Annahme vorgelegt.
Request angenommen.

Governance-Beziehung wird verifiziert...
Neue Beziehung erfolgreich verifiziert.
```

Die Meldungen unterscheiden ausdrücklich:

- **Neuer Request** — `Governance Request erstellen...` und `Request erstellt: <RequestId>`.
- **Wiederverwendeter Pending Request** — `Vorhandener Request wird verwendet: <RequestId>`. Eine Wiederverwendung wird nie als Erstellung gemeldet.
- **Fehlgeschlagene Erstellung** — `Request-Erstellung fehlgeschlagen.` mit dem tatsächlichen Grund.
- **Ausstehende Genehmigung** — `Genehmigung ausstehend.` mit der Request-ID.
- **Fehlgeschlagene Annahme** — `Request-Annahme fehlgeschlagen.` mit dem tatsächlichen Grund.
- **Verifizierte Neuanlage** — `Neue Beziehung erfolgreich verifiziert.`
- **Verifizierte Aktualisierung** — `Beziehung erfolgreich aktualisiert und verifiziert.`
- **Angenommen, aber nicht verifiziert** — `Beziehung noch nicht verifiziert.` und `Request angenommen, endgültiger Beziehungszustand unbestätigt.`
- **Fehlgeschlagene Verifikation** — `Verifikation fehlgeschlagen.` mit dem tatsächlichen Grund.

Nach der Ausführung erscheint eine knappe Zusammenfassung mit den vier Kernzählern:

```text
AUSGABE ABGESCHLOSSEN
---------------------
Member geprüft: 1 | Neue Beziehungen: 1 | Aktualisiert: 0 | Fehlgeschlagen: 0

[D] Ausgabedetails
[Z] Zurück zum Bereitstellungsumfang
[H] Hauptmenü
```

Nur **verifizierte** Beziehungen zählen als erstellt oder aktualisiert. Eine angenommene, aber nicht verifizierte Änderung wird nie als Erfolg gezählt. Weitere Angaben erscheinen ausschließlich, wenn sie tatsächlich auftreten: `Genehmigung ausstehend`, `Blockiert`, `Ausgeschlossen` und `Nicht verifiziert`. Nullzähler werden ausgeblendet. Sind alle ausgewählten Beziehungen bereits aktuell, erscheint statt einer reinen Nullzeile `Keine Änderungen erforderlich.`

`[D] Ausgabedetails` zeigt die vollständige operative Evidenz aus dem bereits ermittelten Ergebnis, ohne weiteren Graph-Aufruf und ohne erneute Ausführung: Template-Name, exakte Template-ID, ausgewählte Version, Umfang, Zielgruppe, Ziel-Tenant-IDs, je Member Identität, Zustand, Aktion, Request-ID, Beziehungs-IDs, Übergangstyp und Verifikationsstatus sowie die Item-Evidenz mit Ausgangs- und Endbeziehung. Zustandsabhängige Abschnitte erscheinen nur, wenn sie gefüllt sind: `AUSSTEHENDE REQUESTS`, `BLOCKIERTE ELEMENTE`, `FEHLGESCHLAGENE ELEMENTE`, `AUSGESCHLOSSENE MEMBER`, `NICHT VERIFIZIERTE ÄNDERUNGEN` und `DIAGNOSE`. `[Z]` kehrt zur Übersicht zurück, `[H]` zum Hauptmenü.

Die Rückwege aus dem Bereitstellungspfad sind eindeutig und führen nie über einen zweiten Abschlussbildschirm:

| Ausgangspunkt | Taste | Ziel |
|---|---|---|
| Bereitstellungsergebnis | `[H]` | Hauptmenü, genau einmal gezeigt |
| Bereitstellungsergebnis | `[Z]` | Bereitstellungsumfang |
| Ausgabedetails | `[H]` | Hauptmenü, genau einmal gezeigt |
| Ausgabedetails | `[Z]` | Bereitstellungsergebnis |
| Template-Auswahl | `[H]` | Hauptmenü (unverändert) |
| Bereitstellungsumfang | `[H]` | Template-Auswahl (unverändert) |

`[H]` aus dem Bereitstellungsergebnis oder aus den Ausgabedetails beendet den Bereitstellungspfad vollständig. Der Abschlussblock der Option `[2]` erscheint danach nicht erneut; es entsteht weder ein zweiter `HAUPTMENÜ`-Zwischenschritt noch eine erneute Inventarabfrage oder ein zusätzlicher Graph-Aufruf.

Unter `-WhatIf` wird der Plan vollständig gezeigt, aber kein Request angelegt, kein Request angenommen, kein Member angemeldet und keine PIM-Rolle aktiviert. Es gibt keinen separaten Simulationsmotor; die vorhandene `-WhatIf`-Behandlung wird verwendet.

Das strukturierte Ergebnis trägt `TemplateId`, `TemplateVersion`, `DeploymentScope`, `SelectedTenantGroup`, `TargetMemberTenantIds`, `PerMemberResults`, `CurrentCount`, `CreateRequiredCount`, `StaleCount`, `PendingCount`, `BlockedCount`, `ExcludedCount`, `RequestsCreated`, `RequestsReused`, `RequestsAccepted`, `RelationshipsVerified`, `RelationshipsCreatedVerified`, `RelationshipsUpdatedVerified`, `FailedCount`, `UnverifiedCount` und `Diagnostics`. Tokens, Autorisierungsheader und Rohobjekte werden nie ausgegeben.

Direkter Aufruf:

```text
$templates = .\governanceRelationships\Get-GovernanceTemplate.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com'
```

Vollständiges Inventar einschließlich manuell angelegter Templates:

```text
$inventory = .\governanceRelationships\Get-GovernanceTemplate.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -TemplateScope All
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

Zeigt Governance-Beziehungen für alle Tenants im Master, für konfigurierte Member oder für einen ausgewählten Member.

Die Datei `governanceRelationships.json` ist der Verwaltungsumfang und kein Sichtbarkeitsfilter. Sie klassifiziert Tenants als konfiguriert, nicht konfiguriert oder mehrdeutig, entfernt aber keine Beziehung aus der Ansicht.

### Beziehungsumfang

- `Alle Beziehungen im Master` (Standard);
- `Nur Beziehungen konfigurierter Member`;
- `Einen konfigurierten Member auswählen`;
- `[H] Zurück`.

### Filter

- nur aktive Beziehungen;
- nur beendete Beziehungen;
- alle Beziehungen.

### Eigenschaften von Option [3]

- reine Master-Operation;
- keine Member-Anmeldung;
- keine Mutation;
- genau ein vollständig paginierter Abruf der Beziehungen und genau ein Abruf der Templates, unabhängig von der Anzahl konfigurierter Member;
- Beziehungen nicht konfigurierter Tenants erscheinen unter `NICHT KONFIGURIERTE TENANTS` mit Tenant-Name und Tenant-ID; Member-Name und FQDN erscheinen nur bei konfigurierten oder mehrdeutigen Membern;
- die Identität eines Members (Name, FQDN, Tenant-ID, Konfigurationsstatus) erscheint genau einmal je Member; die Beziehungen darunter zeigen nur Template, Version, Status, Template-Einstufung und die vollständige Beziehungs-ID;
- bei auffälligen Zuständen (Template nicht im Inventar, nicht nachverfolgt, fehlerhaft oder unbekannt, mehrdeutige Konfiguration) steht der Grund mit den stabilen IDs auch ohne `-Diagnostic` in der Anzeige; alle weiteren Metadaten (Template-ID, Governed- und Governing-Tenant-ID, `createdType`, Erstellzeit, Systembeziehung, Graph-Rohdaten) stehen in der Logdatei und in den strukturierten Ergebnisobjekten, erscheinen aber nicht auf der Konsole; `-Diagnostic` ergänzt ausschließlich die technische Ausführungsspur;
- die Konfigurationszustände lauten `Konfiguriert`, `Nicht konfiguriert` und `Mehrdeutig`; ein Member in mehreren Gruppen, mit widersprüchlichen Tenant-IDs oder mit einer Tenant-ID unter zwei FQDNs ist mehrdeutig und wird nie einer Gruppe zugeordnet;
- nicht auflösbare Member-FQDNs erscheinen als Diagnose und brechen die Auflistung nicht ab;
- die Domänen nicht konfigurierter Tenants werden nicht aufgelöst; es werden keine `CrossTenantInformation`-Scopes angefordert;
- angezeigte Zeilen und Zähler stimmen immer überein;
- unbekannte zukünftige Statuswerte bleiben in der Ansicht `Alle` erhalten;
- stabile Identität über Relationship-, Tenant- und Template-IDs;
- konfigurierte Member zuerst in Konfigurationsreihenfolge, danach mehrdeutige Member und zuletzt nicht konfigurierte Tenants nach `governedTenantName` und Tenant-ID;
- zusätzliche Ergebnisfelder `MemberConfigurationState`, `GovernedTenantName`, `TemplateManagementState`, `TemplateExists`, `IsSystemRelationship` und `CreatedType`; `OriginalObject` bleibt erhalten;
- der konfigurierte `memberName` hat Vorrang vor dem von Graph gelieferten `governedTenantName`;
- fehlende Tenant-IDs werden je FQDN höchstens einmal je Toolkit-Sitzung aufgelöst; ein fehlgeschlagener Versuch wird im nächsten Menüschritt erneut unternommen. Für Produktion wird empfohlen, `tenantId` in der Konfiguration zu hinterlegen.

Beispiel der Anzeige (Standardumfang, nur aktive Beziehungen):

```text
GOVERNANCE-BEZIEHUNGEN
----------------------
Umfang: Alle Beziehungen im Master | Filter: Aktiv
Beziehungen: 6 | Konfiguriert: 3 | Nicht konfiguriert: 3

[1] Member002 | m365x61557987.onmicrosoft.com
    Tenant-ID: 0abf2c12-afae-4eec-928f-c24449740bc5
    Status: Konfiguriert | Aktive Beziehungen: 3

    [1.1] Bnk-Tier0-01 | v4 | active | Managed
          ID: 1d7a603c-bdc0-42d2-95f3-a2961c930030

NICHT KONFIGURIERTE TENANTS
---------------------------
Tenants: 1 | Beziehungen: 3

[1] Member001 | 71eb790d-02b5-42d7-9f96-56bce0ba5f49
    [1.1] Bnk-Tier0-01 | v4 | active | Managed
          ID: c6235dc2-535f-42cf-8556-0f228039b721
```

Nach dem Inventar folgt unmittelbar die Navigation. Ein zusätzlicher Block `AUSGABE ABGESCHLOSSEN` mit `Vorgang`, `Ergebnis` und denselben Zählern entfällt, weil das Inventar diese Angaben bereits enthält:

```text
[D] Ausgabedetails
[H] Hauptmenü
```

`[D]` zeigt die vollständigen Beziehungsdetails aus dem bereits ermittelten Ergebnis (Beziehungs-IDs, Template-IDs, Tenant-IDs, Metadaten, konfigurierte und nicht konfigurierte Tenants) ohne zusätzlichen Graph-Aufruf. `[Z] Zurück zur Übersicht` kehrt zur Kompaktübersicht zurück, `[H]` zum Hauptmenü. Fehler und unvollständige Inventare behalten ihre Meldungen und Diagnosen; ein erfolgreich gelesenes, aber leeres Inventar zeigt `Beziehungen: 0` mit dem Hinweis, dass keine Beziehungen dem Filter entsprechen.

Direkter Aufruf:

```text
$relationships = .\governanceRelationships\Get-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -RelationshipStatus All
```

Mit Beziehungsumfang und Inventarvertrag:

```text
$inventory = .\governanceRelationships\Get-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '<master>.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\<master>.onmicrosoft.com' `
    -RelationshipScope AllInMaster `
    -InventoryContract
```

Weitere Umfänge: `-RelationshipScope ConfiguredMembers` (nur konfigurierte Member) und `-RelationshipScope OneMember -GovernedTenantFqdn '<member>.onmicrosoft.com'` (ein konfigurierter Member).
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

### Konsolendarstellung von Option [4]

Der normale Vergleichsbericht trennt konfigurierte Member und nicht konfigurierte Tenants in zwei Abschnitte. Er beantwortet, welcher Member geprüft wurde, wie viele Beziehungen `Current`, `Missing` oder `Stale` sind, ob Handlungsbedarf besteht, welche Ausnahmebefunde vorliegen und ob aktive Beziehungen zu Tenants bestehen, die in der Konfiguration fehlen:

```text
BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS
-------------------------------------
Member geprüft: 2 | Mit Handlungsbedarf: 0 | Nicht konfigurierte Tenants: 1

KONFIGURIERTE MEMBER
====================

Member002 | m365x61557987.onmicrosoft.com
Current: 5 | Missing: 0 | Stale: 0

Member001 | m365b494960.onmicrosoft.com
Current: 5 | Missing: 0 | Stale: 0

Keine Abweichungen bei konfigurierten Membern.

NICHT KONFIGURIERTE TENANTS
==========================

Member003 | 0abf2c12-afae-4eec-928f-c24449740bc5
Status: UntrackedTenant
Aktive Beziehungen: 2
  Bnk-Tier0-01 | v4 | active | Managed
  LAB-DirectoryReaders | v1 | active | Untracked
```

Bei mehreren geprüften Membern steht die Gesamtaussage vor den Memberblöcken, und jeder Member erhält genau einen Block mit seiner Identität und den drei Pflichtzählern:

```text
BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS
-------------------------------------
Member geprüft: 3 | Mit Handlungsbedarf: 1

KONFIGURIERTE MEMBER
====================

Member001 | member001.onmicrosoft.com
Current: 3 | Missing: 0 | Stale: 0

Member002 | member002.onmicrosoft.com
Current: 2 | Missing: 1 | Stale: 1

Member003 | member003.onmicrosoft.com
Current: 4 | Missing: 0 | Stale: 0

HANDLUNGSBEDARF
---------------
Aktualisieren:
  Bnk-Tier1-01 | v2 → v3

Optional bereitstellen:
  1. Bnk-Tier2-01 | v1
```

Regeln der Darstellung:

- `Current`, `Missing` und `Stale` erscheinen immer; alle übrigen Zähler nur, wenn sie ungleich `0` sind.
- `Stale` erscheint als Versionsübergang `v<aktuell> → v<Ziel>`; die frühere Wiederholung von Zustand, Aktion und Version entfällt.
- `Missing` erscheint unter `Optional bereitstellen` als rein informative, nummerierte Fundstelle. `Missing` ist ein Bewertungsbefund und autorisiert keine Ausführung; Option `[4]` bleibt unverändert schreibfrei und bietet keine Template-Auswahl an.
- Ein nachweislich leeres Template erzeugt kein Bereitstellungsangebot; der Zähler `Missing` bleibt davon unberührt.
- Ausnahmebefunde erscheinen unter `WEITERE BEFUNDE` mit Zähler, stabilen IDs und dem strukturierten Klassifikationsgrund: `Orphan`, `Empty`, `OtherGroup`, `PendingRequest`, `Doppelte Beziehungen`, `Doppelte Requests`, `Unklarer Requeststatus` und `Daten nicht verfügbar`.
- `ONBOARDING ERFORDERLICH`, `AUSSTEHENDES ONBOARDING` und `FEHLGESCHLAGENE MEMBER` bleiben unverändert sichtbar; eine fehlgeschlagene Bewertung wird nie als „alles aktuell“ dargestellt.
- `Keine Abweichungen festgestellt.` erscheint nur, wenn alle geprüften Member `Current` sind und weder Ausnahmebefunde noch Onboarding- oder Fehlerfälle vorliegen.
- Die früheren Abschnitte `MEMBER-ÜBERSICHT` und `NÄCHSTE SCHRITTE` entfallen; Empfehlungen nennen nur noch die tatsächlich betroffene Folgeoption `[1]`, `[5]` oder `[6]`.
- Eine bestehende Beziehung zu einem nicht nachverfolgten Template erscheint als `Current` oder `Stale` und wird in denselben Zählern geführt. Ein solcher Befund wird in Option `[5]` über denselben Wartungslebenszyklus aktualisiert wie eine verwaltete Beziehung.

#### Nicht konfigurierte Tenants

Der Abschnitt `NICHT KONFIGURIERTE TENANTS` beantwortet die zweite, rein lesende Abgleichsrichtung Master→Konfiguration: aktive Governance-Beziehungen des Masters, deren `governedTenantId` in keiner verlässlich aufgelösten konfigurierten Member-Identität vorkommt.

- `UntrackedTenant` beschreibt den **Tenant**, nicht die einzelne Beziehung. Je kanonischer Tenant-ID entsteht genau ein Block mit `Status: UntrackedTenant` und der Anzahl seiner aktiven Beziehungen.
- Die Zuordnung erfolgt ausschließlich über die kanonische Tenant-ID. Anzeigenamen, FQDNs, Template-Namen, Gruppenpräfixe und Arraypositionen entscheiden nie. Derselbe Tenant erscheint auch bei abweichender Schreibweise oder abweichendem Anzeigenamen genau einmal.
- Die Identitätszeile zeigt `TenantName | TenantId`. Fehlt der von Graph gelieferte Anzeigename, erscheint die Tenant-ID als Identität; ein Name wird nie aus einem Template-Namen oder FQDN abgeleitet.
- Die Mitgliedschaftsgrenze ist die **vollständige Konfiguration**, nicht die ausgewählte Vergleichsmenge. Ein konfigurierter, aber nicht ausgewählter Member wird nie als `UntrackedTenant` eingestuft.
- Die Template-Einstufung jeder Beziehung bleibt unabhängig: `Managed`, `Untracked`, `System`, `Malformed`, `Unknown` oder `Nicht im Inventar`. Sie stammt ausschließlich aus `TemplateManagementState` und `TemplateExists`; ein `Bnk`-, `Atr-` oder `Rss-`Namenspräfix allein macht eine Beziehung nicht verwaltet.
- Ein nicht konfigurierter Tenant macht seine Beziehungen nicht zu `Orphan`-Befunden. Ein fehlendes Template bleibt `Nicht im Inventar`; ist das Template-Inventar unvollständig, weist der Hinweis ausdrücklich darauf hin, dass ein fehlendes Template nicht belastbar ist.
- Der Befund ist rein informativ. Er erhöht weder `Member geprüft` noch `Mit Handlungsbedarf` und wird nie zu einem Update-, Onboarding-, Request-, Bereinigungs- oder Beendigungskandidaten.

Der Abschnitt erscheint nur bei belegtem Befund. Drei Ausgänge werden ausdrücklich unterschieden:

| Ausgang | Darstellung |
|---|---|
| `Verified` | Abschnitt `NICHT KONFIGURIERTE TENANTS` mit allen Tenants; Kopfzeile nennt `Nicht konfigurierte Tenants: <n>` |
| `Empty` | Kein Abschnitt und kein Tenant-Zähler; `Keine Abweichungen festgestellt.` bleibt unverändert |
| `Suppressed` | Abschnitt `HINWEIS` mit dem tatsächlichen Grund; kein Nullzähler und keine Aussage „keine Abweichungen“ |

`Suppressed` bedeutet ausdrücklich **nicht**, dass keine unkonfigurierten Tenants existieren. Die Einstufung wird unterdrückt, wenn das Beziehungsinventar nicht nachweislich vollständig paginiert gelesen wurde, wenn ein konfigurierter Member mehrdeutig konfiguriert ist, wenn seine Tenant-ID nicht auflösbar ist oder wenn keine einzige konfigurierte Tenant-ID verlässlich bekannt ist. In diesen Fällen bleibt die Memberbewertung vollständig sichtbar; nur die Tenant-Aussage entfällt.

Bei einem belegten Tenant-Befund lautet die Abschlusszeile `Keine Abweichungen bei konfigurierten Membern.` — sie gilt dann ausdrücklich nur für die konfigurierten Member, weil der Tenant-Abschnitt folgt.

Die vollständigen Zähler, Bewertungszustände, Template- und Beziehungs-IDs, Request-IDs, Versionsangaben, Klassifikationsgründe, Duplikate, nicht verfügbaren Daten sowie Onboarding- und Bereinigungsbefunde bleiben über `[D] Ausgabedetails` und in den strukturierten Ergebnissen erhalten. Der Abschlussblock der Option `[4]` wiederholt diese Vergleichszähler nicht; er nennt nur den Vorgang, das Ergebnis und die Zahl der geprüften Member.

In `[D] Ausgabedetails` trägt jede Bewertung zusätzlich ihre `Template-Klassifikation`. Bei einem nicht nachverfolgten Template erscheinen außerdem `Wartungszulässig` und `Ausführung über [5]: Gleicher Wartungslebenszyklus` sowie die strukturierten Zulässigkeitsgründe. Nach den Memberabschnitten folgt der Abschnitt `NICHT KONFIGURIERTE TENANTS` mit `Tenant-ID`, `Tenant-Name`, `Konfiguration`, `Aktive Beziehungen` und je Beziehung `Beziehung-ID`, `Template-ID`, `Template-Name`, `Template-Version`, `Template-Klassifikation`, `Template im Inventar`, `Status`, `CreatedType` und `Systembeziehung`. Bei unterdrückter Prüfung erscheint dort der tatsächliche Grund. Die Ansicht liest ausschließlich den bereits vorliegenden strukturierten Befund: kein zusätzlicher Graph-Aufruf, keine Member-Anmeldung, keine PIM-Aktivierung und keine Mutation. `OriginalObject` wird nie ausgegeben. Die Bewertung selbst bleibt rein lesend; Option `[4]` authentifiziert keinen Member und ruft keinen Graph-Schreibendpunkt auf.

#### Kompaktnavigation der Option `[4]`

Der erfolgreiche Vergleich zeigt seine vollständige Ausgabe und danach unmittelbar die Navigation. Ein zusätzlicher Block `AUSGABE ABGESCHLOSSEN` mit `Vorgang`, `Ergebnis` und denselben Zählern entfällt, weil der Vergleichsbericht diese Angaben bereits enthält:

```text
BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS
-------------------------------------
Member geprüft: 2 | Mit Handlungsbedarf: 0 | Nicht konfigurierte Tenants: 1

KONFIGURIERTE MEMBER
====================

Member002 | m365x61557987.onmicrosoft.com
Current: 5 | Missing: 0 | Stale: 0

Member001 | m365b494960.onmicrosoft.com
Current: 5 | Missing: 0 | Stale: 0

Keine Abweichungen bei konfigurierten Membern.

NICHT KONFIGURIERTE TENANTS
==========================

Member003 | 0abf2c12-afae-4eec-928f-c24449740bc5
Status: UntrackedTenant
Aktive Beziehungen: 2
  Bnk-Tier0-01 | v4 | active | Managed
  LAB-DirectoryReaders | v1 | active | Untracked

[D] Ausgabedetails
[H] Hauptmenü
```

Die Navigation folgt denselben Regeln wie bei `[2]` und `[3]`:

- `[D] Ausgabedetails` öffnet die vollständigen Ausgabedetails aus dem bereits ermittelten Ergebnis; es entsteht kein zusätzlicher Graph-Aufruf, keine Member-Anmeldung und keine PIM-Aktivierung.
- `[H] Hauptmenü` kehrt unmittelbar zum tatsächlichen Hauptmenü zurück.
- In der Detailansicht kehrt `[Z] Zurück zur Übersicht` zur Kompaktnavigation zurück; der entfernte Abschlussblock wird dabei nicht wiederhergestellt. `[H]` führt auch von dort direkt zum Hauptmenü.
- Genau eine Leerzeile trennt den Vergleichsbefund von der Navigation; zwischen `[D]` und `[H]` steht keine Leerzeile.
- Leere und ungültige Antworten werden wiederholt, ohne eine Aktion auszulösen.

Die drei Ausgänge des UntrackedTenant-Befunds bleiben unabhängig von der Kompaktnavigation sichtbar:

| Ausgang | Darstellung |
|---|---|
| `Verified` | Abschnitt `NICHT KONFIGURIERTE TENANTS` mit allen Tenants und dem Tenant-Zähler in der Kopfzeile |
| `Empty` | Kein Tenant-Abschnitt, kein Tenant-Zähler; `Keine Abweichungen festgestellt.` bleibt unverändert |
| `Suppressed` | Abschnitt `HINWEIS` mit dem tatsächlichen Grund; keine Aussage „keine Abweichungen“ |

Der Kompaktmodus betrifft ausschließlich den Abschlussblock, nicht den Vergleichsbericht. Eine unterdrückte Prüfung wird deshalb nie verdeckt: der `HINWEIS` mit dem tatsächlichen Grund erscheint unabhängig davon, dass der Vorgang erfolgreich abgeschlossen wurde.

Fehlerhafte und unvollständige Läufe erreichen den Kompaktzweig nicht. Graph-Abruffehler, unvollständige Beziehungs- oder Template-Inventare, nicht auflösbare oder mehrdeutig konfigurierte Member, `DataUnavailable`-Befunde und Teilausfälle behalten ihren bestehenden Fehlerdialog mit `[D] Diagnosedetails`. Ein unvollständiger Vergleich wird nie als erfolgreicher Vergleich dargestellt; die Erfolgsbewertung stammt ausschließlich aus dem bestehenden Vorgangsstatus und nicht aus der bloßen Anwesenheit einzelner Ergebnisse.

Die Optionen `[1]`, `[5]` und `[6]` behalten ihren Abschlussblock unverändert. Option `[7]` bleibt `In Vorbereitung`.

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

`Missing` und `Stale` gelten unabhängig von der Template-Klassifikation. Eine bestehende `Stale`-Beziehung zu einem
`UntrackedTemplate` durchläuft denselben Lebenszyklus wie eine verwaltete Beziehung: Request-Wiederverwendung oder
-neuanlage, Member-Anmeldung, explizite Annahme und Master-Verifikation. Maßgeblich sind ausschließlich die exakten
Identitäten und Versionen, nie der Template-Name oder das Präfix.

Ein `UntrackedTemplate` **ohne** bestehende aktive Beziehung erzeugt kein `Missing` und damit kein Plan-Item, keinen
Request und keine Member-Anmeldung. Das Anlegen neuer Beziehungen aus nicht verwalteten Templates bleibt dem späteren
Bereitstellungsablauf der Option `[2]` vorbehalten.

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

### Konsolendarstellung von Option [5]

Liegt ein echter Null-Aktions-Ausgang vor, zeigt das Aktualisierungsergebnis nur die geprüften Member und die erforderlichen Aktualisierungen. Die vollständige Zählerliste mit rund 20 Nullwerten und eine reine Null-Member-Zeile entfallen. Der Hinweis `Keine Änderungen erforderlich.` erscheint dabei nicht doppelt: Im interaktiven Toolkit zeigt ihn der gemeinsame Abschlussblock als Ergebniszeile, bei direktem Aufruf von `Update-GovernanceRelationship.ps1` bleibt er im Aktualisierungsergebnis selbst stehen.

Ein Null-Aktions-Ausgang liegt nur vor, wenn gleichzeitig gilt:

- mindestens ein Member wurde geprüft;
- keine erforderlichen Updates, keine gefundenen, erstellten, angenommenen, übersprungenen oder weiterhin ausstehenden Requests;
- keine fehlgeschlagene Erstellung, Annahme oder Verifikation;
- keine blockierten Member und keine blockierten Elemente;
- keine ausgeschlossenen `OtherGroup`-Elemente;
- keine ausschließlich über Option `[1]` oder `[6]` bearbeitbaren Elemente;
- kein Member mit Fehler und kein ausgeführter Beziehungsübergang.

Sobald blockierte Elemente, ausstehende Requests, Fehler, `OtherGroup`-Ausschlüsse, Onboarding- oder Bereinigungshinweise vorliegen, bleibt die vollständige Darstellung mit `MEMBER-ÜBERSICHT`, `BLOCKIERTE ELEMENTE`, `BEZIEHUNGSÜBERGANG` und `NÄCHSTE SCHRITTE` unverändert. Gemischte Member-Ergebnisse werden nie verkürzt, nur weil ein einzelner Member bereits aktuell ist. Die strukturierten Ergebnisobjekte und ihre Zähler bleiben in beiden Fällen unverändert.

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
| Request erstellen | beta (Standardform `governancePolicyTemplate@odata.bind`); v1.0 nur auf ausdrückliche Anforderung der historischen Form | Master |
| Request annehmen | v1.0 | Member |
| Beziehung per ID revalidieren | v1.0 | Master |
| Beziehung beenden | v1.0, kein Beta-Fallback | Member |
| Beendigung per ID verifizieren | v1.0 | Master |

Die Endpunktwahl beim Anlegen eines Governance Requests folgt der Request-Form, nicht einer pauschalen API-Version. Die vom Toolkit erzeugte Standardform `BetaPolicyTemplateBinding` verwendet den Navigationseigenschafts-Schlüssel `governancePolicyTemplate@odata.bind`; dieser Schlüssel ist ausschließlich in beta verfügbar, während v1.0 ihn mit HTTP 400 `Invalid bind property name tenantGovernancePolicyTemplate` ablehnt. Der Aufruf geht deshalb direkt gegen beta, ohne vorherigen v1.0-Versuch und ohne Warnung im Normalbetrieb. Die historische Form `V1PolicyTemplateBinding` mit `tenantGovernancePolicyTemplate@odata.bind` bleibt für Aufrufer erhalten, die sie ausdrücklich verlangen; nur für diese Form ist ein einmaliger Rückfall auf beta zulässig. Alle übrigen Tenant-Governance-Operationen bleiben unverändert auf v1.0. Die Verwendung von Beta-Endpunkten in Produktionsumgebungen ist mit dem Service Owner zu klären.

## End-to-End-Ablauf (Onboarding und Reconciliation)

Der breite End-to-End-Lauf verarbeitet einen Master und bis zu 20 Member in einem Prozess. Er wird über
`Invoke-GovernanceRelationship.ps1` gestartet und läuft über `Invoke-HandshakeBatch`.

### Betriebsmodi je Member

Der Modus wird rein lesend bestimmt und beeinflusst den weiteren Ablauf:

| Modus | Bedingung | Verhalten |
|---|---|---|
| `onboarding` | Zwischen Master und Member besteht keine aktive Beziehung | Der Member sendet eine Einladung; der Master bestätigt sie |
| `reconciliation` | Mindestens eine aktive Beziehung (Status `active`) besteht | Keine Einladung; Anmeldung und Rolle werden bestätigt, danach folgt Phase 2 |

Der Verwaltungsfilter für Phase 2 (`Test-ManagedRelationship`: nicht `addOnTenant`, nicht Template `default`,
Status `active`) beeinflusst den Modus nicht.

### Phase 1 und Phase 2

- **Phase 1** sendet die Einladung und bestätigt sie im Master. Sie läuft immer.
- **Phase 2** läuft nur mit `-ConfigurationPath` und in derselben offenen Member-Sitzung, ohne zweite
  Member-Anmeldung. Sie ermittelt die verwalteten Templates der Tenant-Gruppe, gleicht sie mit den aktiven
  Beziehungen und offenen Requests ab (`Missing`, `Stale`, `Current`, `PendingRequest`), legt für fehlende und
  veraltete Templates je einen Request im Master an, nimmt ihn im Member an und prüft im Master, dass die
  Beziehung aktiv ist.
- Ohne `-ConfigurationPath` entfällt Phase 2; es läuft nur Phase 1.

### Einladungseinstellung des Masters

Nur wenn mindestens ein Member im Modus `onboarding` ist, liest das Toolkit die Einstellung
`canReceiveInvitations` des Masters. Ist sie deaktiviert, bricht der Lauf **vor der ersten Member-Anmeldung**
ab. Ein Fehler im Master (Tenant-ID, Anmeldung, Rolle, Einladungseinstellung) beendet den Lauf mit einer
Ausnahme, bevor ein Member bearbeitet wird. Eine nicht auflösbare Tenant-ID eines Members macht nur diesen
Member zu `Failed`; der Stapel läuft weiter.

### Member-Obergrenze

Höchstens 20 Member je Lauf. Eine unbeaufsichtigte Ausführung gibt es nicht.

### PIM: Mindestalter und Erneuerungsgrenze

- Liegt der Beginn der Aktivierung weniger als 5 Minuten zurück, erlaubt PIM das Deaktivieren noch nicht: Das
  Toolkit stoppt mit der Wartezeit und deaktiviert nichts.
- Erneuert wird ausschließlich eine aktive Zuweisung mit `assignmentType` `Activated`. Eine direkt zugewiesene
  (`Assigned`) oder nicht erkennbare Zuweisung wird nicht erneuert; das Toolkit stoppt mit einer klaren Meldung.
- Gelingt `selfDeactivate` und scheitert die Neuaktivierung, ist der Tenant `Failed`
  ("Rolle deaktiviert, Neuaktivierung fehlgeschlagen").

### Mindestlaufzeiten der Tokens

- Vor jedem Member wird die Restlaufzeit des Master-Tokens geprüft, nach der Anmeldung eines Members die des
  Member-Tokens (jeweils Claim `exp`). Bleiben weniger als 15 Minuten, wird dieser Member abgebrochen.
- Vor dem ersten Schreibzugriff von Phase 2 müssen beide Tokens noch mindestens 5 Minuten gelten.
- Tokens werden nicht erneuert. Läuft das Master-Token ab, trifft das alle noch offenen Member; sie sind in
  einem neuen Lauf zu bearbeiten.

### Erkennung der Delegation über den Token

Ein Master-Konto hat im Member üblicherweise kein Benutzerobjekt. Das Toolkit prüft deshalb im Member zuerst
das Token, bevor ein `/me`- oder PIM-Aufruf erfolgt:

- Stammt das Konto laut Claim `idp` aus dem Master-Tenant und enthält der Claim `wids` die Rolle
  `Tenant Governance Administrator`, wird sie verwendet; sonst `Global Administrator` mit Warnung.
- Auf diesem Weg gibt es kein `/me`, keine PIM-Abfrage, keine Aktivierung, keine zweite Anmeldung und kein
  Rollenende; die Restlaufzeit zählt allein am Token (Claim `exp`, mindestens 15 Minuten).
- Fehlen beide Rollen im Token, stoppt der Member mit dem Hinweis, Gruppenmitgliedschaft im Master und Rolle im
  Template zu prüfen.

### Propagations- und Wiederholungsregeln

- Der Master wartet mit Backoff **2, 4, 8, 16 Sekunden, danach höchstens 30 Sekunden** je Wartevorgang, begrenzt
  durch `-TimeoutMinutes`.
- Höchstens **7 Versuche** je Graph-Aufruf.
- Das Anlegen der Requests bricht beim ersten Fehler ab: weitere Aufrufe würden mit hoher Wahrscheinlichkeit
  ebenfalls scheitern und den Schutzschalter der Engine öffnen. Bereits angelegte Requests werden noch
  angenommen und geprüft.
- Ein leeres Template ohne Beziehung (weder Rollenzuweisungen noch Anwendungen) wird nicht angefordert.
- Besteht für ein Template schon ein offener Request (`PendingRequest`), wird kein weiterer angelegt; der
  vorhandene Request wird angezeigt, bestätigt und angenommen.

### Sitzungslebensdauer

Die Master-Sitzung bleibt für den gesamten Lauf offen. Eine Member-Sitzung bleibt von der ersten Anmeldung bis
zum Ende oder Fehlschlag dieses Members offen. Ein Fehler bei einem Member – auch ein geöffneter Schutzschalter
der Engine – macht nur diesen Member zu `Failed`; der Stapel läuft weiter.

### Ergebnisstatus und Exitcode

Je Member entsteht ein Ergebnisobjekt mit einem der Status:

| Status | Bedeutung |
|---|---|
| `Invited` | Phase 1 abgeschlossen; Phase 2 entfiel oder steht aus |
| `Ready` | Alle Schritte gelungen |
| `Pending` | Ein gültiger, offener Request bleibt zur Annahme |
| `Planned` | Nur unter `-WhatIf`; es wurde nichts geschrieben |
| `Failed` | Mindestens ein Schritt ist fehlgeschlagen |

Der **Exitcode ist 1**, wenn mindestens ein Member `Failed` ist; sonst 0. Fehler vor dem ersten Member
(Master) beenden das Skript mit einer Ausnahme. Eine abgelehnte Beziehung lässt den Member `Ready`.

### Externe Endpunkte

Außer Microsoft Graph wird nur der öffentliche OpenID-Metadatenendpunkt von `login.microsoftonline.com`
abgefragt (FQDN zu Tenant-ID, ohne Anmeldedaten). Tokens werden nie gespeichert, protokolliert oder in
Fehlertexte übernommen.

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

`-Diagnostic` ist eine dedizierte technische Ausführungsspur. Sie erklärt während des Laufs, was intern geschieht, und erweitert keine fachlichen Inventare. Die Business-Logik und Ergebnisobjekte ändern sich dadurch nicht.

Die Spur verwendet feste Präfixe:

| Präfix | Inhalt |
|---|---|
| `AUTH` | Ziel-Tenant, Anmeldekontext, Kontobestätigung, erneute Anmeldung |
| `TOKEN` | Tenant-ID-Prüfung, delegierte Anmeldung, Pflicht-Scopes, Rollen im Claim `wids` |
| `PIM` | Rollenprüfung, Eignung, Aktivierungs- oder Erneuerungsentscheidung, feste Dauer `PT2H`, Aktivierungsergebnis, Restlaufzeit, Lesezugriff |
| `GRAPH` | HTTP-Methode, API-Version, Endpunktpfad, Tenant-Kontext, Status, Wiederholungsversuch und -grund, `request-id` und `client-request-id` |
| `PHASE` | Operation und Phase, betroffener Member-Tenant, Abschluss des Template-Inventars |
| `VERIFY` | Verifikationsversuche und -ergebnisse |
| `ERROR` | strukturierte technische Fehlermetadaten |

Beispiel:

```text
[AUTH] Tenant: master.example.com (00000000-0000-0000-0000-0000000000a1)
[AUTH] Konto bestätigt: admin@master.example.com
[TOKEN] Tenant-ID geprüft: 00000000-0000-0000-0000-0000000000a1
[TOKEN] Erforderliche Scopes vorhanden: 8/8
[PIM] Rolle 'Tenant Governance Administrator' ist in master.example.com bereits aktiv, Restlaufzeit 59 Minuten
[GRAPH] GET v1.0 /v1.0/directory/tenantGovernance/governancePolicyTemplates (Tenant: master.example.com)
[GRAPH] HTTP 200 (request-id: 1f2e3d4c-...)
[PHASE] Template-Inventar abgeschlossen: 7 Einträge
```

Ohne `-Diagnostic` erscheinen keine technischen Ausführungszeilen. Die Normalansicht bleibt eine kompakte operative Zusammenfassung mit allen Warnungen, Bestätigungen und Abschlussblöcken. Die Logdatei enthält die technischen Zeilen immer.

Fachliche Detailzeilen (vollständige Template-Zuweisungen, Beziehungsmetadaten, Request-Historie, Cleanup-Auswirkungen) sind keine technische Ausführungsspur. Sie stehen stets in der Logdatei und erscheinen im interaktiven Betrieb ausschließlich in der Ausgabedetails-Ansicht `[D]` des Abschlussblocks; `-Diagnostic` zeigt sie nicht.

### Fehlernavigation im Toolkit

Nach einem Laufzeitfehler bietet das Toolkit:

- `[D]` Diagnosedetails;
- `[R]` Vorgang erneut versuchen;
- `[H]` zurück zum Hauptmenü.

`[D] Diagnosedetails` zeigt Vorgang, Tenant, Zeitpunkt, Ausnahmetyp, Fehlermeldung, HTTP-Status, Graph-Fehlercode, Graph-Request-IDs, sicheren Stacktrace und die originale `ErrorRecord`-Information. Diagnosedetails werden vor der Ausgabe bereinigt.

Davon getrennt bietet der Abschlussblock einer erfolgreich abgeschlossenen Operation `[D] Ausgabedetails` für die operativen Ergebnisse an; Einzelheiten stehen im Abschnitt [Interaktive Ausgabedetails `[D]`](#interaktive-ausgabedetails-d).

## Konsolendarstellung

Das Toolkit verwendet strukturierte Phasenüberschriften, Symbole und Farben. Bei nicht geeigneten Hosts oder gesetztem `NO_COLOR` wird automatisch auf ASCII ohne Farben zurückgefallen.

Die Konsolenausgabe ist platzsparend aufgebaut:

- höchstens eine Leerzeile zwischen Abschnitten und keine Leerzeile direkt unter einer Überschrift (die Logdatei behält jede Zeile);
- zusammengehörige Zähler stehen gepackt in einer Zeile, zum Beispiel `Current: 3 | Missing: 0 | Stale: 0`, bei weniger als 100 Spalten höchstens drei, ab 100 Spalten höchstens vier je Zeile;
- die Member-Identität erscheint einmal je Member und nicht je Beziehung;
- der Vergleichsbericht der Option `[4]` zeigt nur die Pflichtzähler `Current`, `Missing` und `Stale` sowie tatsächlich vorhandene Ausnahmebefunde; Nullzähler entfallen;
- lange Zeilen werden an Wortgrenzen umgebrochen; IDs, GUIDs, FQDNs, Request-IDs und Fehlermeldungen werden nie gekürzt oder getrennt;
- Pläne, Blockierungsgründe, Request-IDs, Bestätigungsaufforderungen, Auswirkungs-Snapshots und Warnungen von Option `[5]` und `[6]` bleiben vollständig sichtbar.

### Abschlussblock der sichtbaren Operationen

Nach jeder erfolgreich abgeschlossenen Menüoperation `[1]` bis `[6]` hält ein gemeinsamer Abschlussblock die Ausgabe sichtbar, bis der Operator mit `[H]` zum Hauptmenü zurückkehrt. Der Block beantwortet in wenigen Zeilen, was ausgeführt wurde, ob es erfolgreich war, wie viele Member betroffen waren, was sich geändert hat und ob Arbeit offen blieb:

```text
AUSGABE ABGESCHLOSSEN
---------------------
Vorgang: Governance-Beziehungen aktualisieren
Ergebnis: Teilweise erfolgreich
Member geprüft: 5 | Member aktualisiert: 1 | Bereits aktuell: 1 | Offene Requests: 1
Blockierte Elemente: 1 | Ausgeschlossene Elemente: 1

[D] Ausgabedetails
[H] Hauptmenü
? Auswahl:
```

Die Ergebniszeile stammt ausschließlich aus den bereits ermittelten Ergebnisfeldern. Die Rangfolge lautet `Fehlgeschlagen`, `Blockiert`, `Teilweise erfolgreich`, `Genehmigung ausstehend`, `Übersprungen`, `Keine Änderungen erforderlich` und `Erfolgreich`. Ein gemischter Lauf mit mindestens einem fehlgeschlagenen und mindestens einem erfolgreichen Member erscheint als `Teilweise erfolgreich` und niemals als vollständiger Fehlschlag. Nullzähler allein begründen keinen Erfolg.

| Operation | Ergebnisbezeichnungen |
|---|---|
| `[1]` Onboarding | `Erfolgreich`, `Teilweise erfolgreich`, `Genehmigung ausstehend`, `Übersprungen`, `Fehlgeschlagen` |
| `[2]` Templates | `Erfolgreich`, `Keine Ergebnisse`, `Fehlgeschlagen` |
| `[3]` Beziehungen | `Erfolgreich`, `Keine Ergebnisse`, `Fehlgeschlagen` |
| `[4]` Vergleich | `Keine Abweichungen`, `Handlungsbedarf`, `Teilweise erfolgreich`, `Fehlgeschlagen` |

Der Abschlussblock der Option `[4]` nennt nur `Member geprüft`; die Vergleichsbefunde selbst stehen im kompakten Vergleichsbericht und vollständig unter `[D] Ausgabedetails`. Dadurch erscheinen die Klassifikationszähler nicht doppelt.
| `[5]` Aktualisierung | `Erfolgreich`, `Teilweise erfolgreich`, `Genehmigung ausstehend`, `Blockiert`, `Übersprungen`, `Keine Änderungen erforderlich`, `Fehlgeschlagen` |
| `[6]` Bereinigung | `Erfolgreich`, `Teilweise erfolgreich`, `Blockiert`, `Übersprungen`, `Keine Bereinigung erforderlich`, `Fehlgeschlagen` |

Zähler mit dem Wert `0` erscheinen nur dann, wenn sie zur Pflichtaussage der Operation gehören; reine Zusatzangaben werden bei `0` ausgeblendet. Sicherheitsrelevante Angaben bleiben unabhängig von ihrem Wert sichtbar, sobald sie auftreten: blockierte Elemente, ausstehende Requests, unverifizierte Beendigungen, fehlgeschlagene Member, ausgeschlossene `OtherGroup`-Elemente sowie Onboarding- und Bereinigungshinweise. Eine unverifizierte Beendigung (`TerminationAcceptedUnverified`, `TerminationOutcomeUnknown`) zählt nie als verifizierte Beendigung.

Die vollständigen Zähler, Itemzustände, Request-IDs, Beziehungs-IDs, Übergangsevidenzen und Diagnosen bleiben unverändert in den strukturierten Ergebnissen und in der Logdatei erhalten. Der Abschlussblock ist reine Darstellung und verändert weder Ergebnisverträge noch Fachlogik.

`-Diagnostic` steuert weiterhin ausschließlich die technische Ausführungsspur (`[AUTH]`, `[TOKEN]`, `[PIM]`, `[GRAPH]`, `[PHASE]`, `[VERIFY]`, `[ERROR]`) und erweitert den Abschlussblock nicht.

### Interaktive Ausgabedetails `[D]`

Für die sichtbaren Operationen `[1]` bis `[6]` bietet der Abschlussblock zusätzlich `[D] Ausgabedetails` an. Die Aktion zeigt die bereits ermittelten operativen Details des abgeschlossenen Vorgangs und wechselt danach zwischen Detailansicht und Zusammenfassung:

```text
AUSGABEDETAILS
--------------
Vorgang: Governance Policy Templates anzeigen
Ergebnis: Erfolgreich
...

[Z] Zurück zur Zusammenfassung
[H] Hauptmenü
? Auswahl:
```

| Taste | Wirkung |
|---|---|
| `B` | öffnet die Template-Auswahl (nur Option `[2]`) |
| `D` | öffnet die Ausgabedetails aus dem Abschlussblock |
| `Z` | kehrt aus den Details zur Zusammenfassung zurück |
| `H` | kehrt aus der Zusammenfassung oder aus den Details direkt zum Hauptmenü zurück |

Die Detailansicht ist eine reine Leseansicht des bereits ermittelten Ergebnisses. Sie wiederholt keinen Vorgang, authentifiziert keinen Member, aktiviert keine PIM-Rolle, sendet keine Graph-Anfrage, erzeugt keine Requests und beendet keine Beziehung. Zusammenfassung und Details lassen sich beliebig oft abwechseln, ohne dass die Fachoperation erneut läuft. Ungültige Eingaben werden mit einem Hinweis auf die zulässigen Tasten wiederholt.

`[B] Nicht nachverfolgte Templates bereitstellen` erscheint ausschließlich in der Kompaktnavigation der sichtbaren Option `[2]` und nur dann, wenn der Launcher das bereits vollständig gelesene Inventar übergibt und darin mindestens ein auswählbares nicht nachverfolgtes Template enthalten ist. Die Aktion öffnet die rein lesende Template-Auswahl (siehe [`[B] Nicht nachverfolgte Templates bereitstellen`](#b-nicht-nachverfolgte-templates-bereitstellen)); sie verwendet dasselbe Inventar ohne weiteren Graph-Aufruf, ohne erneute Anmeldung und ohne PIM-Aktivierung. Nach `[H]` in der Auswahl erscheint dieselbe Kompaktnavigation erneut. Die Optionen `[1]`, `[3]`, `[4]`, `[5]` und `[6]` bieten `[B]` nicht an.

Nach einer gültigen Template-Auswahl folgt unmittelbar der Bereitstellungsumfang: ein konfigurierter Member-FQDN oder direkt eine der drei konfigurierten Tenant-Gruppen. Die Zielauswahl verwendet die bereits geladenen Konfigurationsdaten, ergänzt fehlende Member-Tenant-IDs über den vorhandenen Sitzungs-Cache und leitet den Onboarding-Zustand aus dem vollständigen Master001-Beziehungsbestand ab. Nach einer gültigen Zielauswahl wird der AKTUALISIERUNGSPLAN automatisch erzeugt und angezeigt; es gibt keine ausdrückliche Planaktion mehr. Die Zielauswahl selbst erzeugt weder einen Request noch eine Beziehung.

Je Operation erscheinen in den Details:

| Operation | Inhalt der Ausgabedetails |
|---|---|
| `[1]` Onboarding | Member-Identität, Tenant-ID, Onboarding-Zustand, Einladung, erwartete und verifizierte Beziehungen, gefundene/erstellte/angenommene/übersprungene/fehlgeschlagene Requests, Member-Konto, Grund, Fehler und Diagnosen |
| `[2]` Templates | vollständige technische Template-Details über den bestehenden Detailrenderer: Template-ID, Beschreibung, Version, Tier, Teil, Rollen- und Anwendungszuweisungen mit Rollen-IDs, Gruppennamen, Gruppen-IDs, App-IDs, Service-Principal-Objekt-IDs, Ressourcen-App-IDs, Berechtigungsnamen, Berechtigungs-IDs und Berechtigungstypen |
| `[3]` Beziehungen | vollständiges Beziehungsinventar mit Umfang und Statusfilter, konfigurierten Membern, nicht konfigurierten Tenants, mehrdeutigen Konfigurationen, Beziehungs-IDs, Template-IDs, Tenant-IDs, `createdType`, Erstellzeit, Systembeziehungs-Kennzeichen und Graph-Rohfeldern |
| `[4]` Vergleich | Zustandsbewusste Gruppen je Member: `AKTUELLE BEZIEHUNGEN` mit bestehendem Zustand und Beziehungs-ID, `VERALTETE BEZIEHUNGEN` mit Versionsübergang, Beziehungs-ID und Template-ID, `FEHLENDE BEZIEHUNGEN` mit Template-ID, `AUSSTEHENDE REQUESTS` mit Request-ID und Status, `VERWAISTE`, `LEERE` und `ANDERE TENANT-GRUPPE` mit Grund und stabilen IDs, `DOPPELTE BEZIEHUNGEN`, `UNKLARER REQUESTSTATUS`, `DATEN NICHT VERFÜGBAR` sowie `REQUEST-HISTORIE` als statusbewusste Zähler je Template |
| `[5]` Aktualisierung | Zustandsbewusste Gruppen je Member: `AKTUELLE BEZIEHUNGEN` mit bestehendem Zustand und Beziehungs-ID, `AKTUALISIERTE BEZIEHUNGEN` und `NEU ERSTELLTE BEZIEHUNGEN` mit Request-ID, Beziehungs-ID und `TransitionType`, `AUSSTEHENDE REQUESTS` mit Request-ID und Genehmigungsstatus, `BLOCKIERTE`, `ÜBERSPRUNGENE`, `FEHLGESCHLAGENE` und `NICHT VERIFIZIERTE` Elemente mit Grund, Diagnose und nächstem Schritt, `AUSGESCHLOSSENE ELEMENTE` sowie `REQUEST-HISTORIE` als Zähler je Template |
| `[6]` Bereinigung | Status und Zähler je Member sowie je Kandidat Kandidatentyp, Beziehungs-ID, Template-ID und -Version, Ausgangsstatus, Bestätigungsentscheidung, Revalidierung, Beendigungsanforderung, Endverifikation, Endstatus, Ergebnisgrund, `client-request-id`, `request-id` und Diagnosen |

Die Detailansicht verwendet ausschließlich bereits vorhandene Ergebnisfelder. Fehlt ein strukturiertes Ergebnis, erscheint ein klarer Hinweis statt einer erfundenen Angabe. Eine unverifizierte Beendigung wird auch in den Details nie als verifizierte Beendigung dargestellt. Fehlertexte werden mit derselben Maskierung wie alle Konsolen- und Logausgaben ausgegeben; Zugriffstokens erscheinen nie.

#### Ausgabedetails der Option `[5]`

Die Detailansicht der Option `[5]` ist zustandsbewusst aufgebaut. Je Member erscheint zuerst die konfigurierte Identität mit `Status` und der Zahl der Beziehungen; danach folgen ausschließlich die tatsächlich belegten Gruppen. Die Zuordnung folgt allein den strukturierten Feldern `State`, `TransitionType`, `AcceptanceStatus` und `VerificationStatus`; Template-Namen und Anzeigepositionen entscheiden nie über die Gruppe.

| Gruppe | Inhalt |
|---|---|
| `AKTUELLE BEZIEHUNGEN` | bestehender Zustand je Template: Version, `Current` und die aktive Beziehungs-ID |
| `AKTUALISIERTE BEZIEHUNGEN` | verifizierte Aktualisierung mit Versionsübergang, Request-ID, Beziehungs-ID und `TransitionType`; bei `ReplacedRelationship` stattdessen alte und neue Beziehung |
| `NEU ERSTELLTE BEZIEHUNGEN` | verifizierte Neuanlage mit Zielversion, Request-ID, Beziehungs-ID und `TransitionType` |
| `AUSSTEHENDE REQUESTS` | ausschließlich tatsächlich ausstehende Requests mit Request-ID und Genehmigungsstatus |
| `BLOCKIERTE ELEMENTE` | Zustand, Grund, Diagnose und nächster Schritt |
| `ÜBERSPRUNGENE ELEMENTE` | übersprungene Annahme mit Grund und nächstem Schritt |
| `FEHLGESCHLAGENE ELEMENTE` | fehlgeschlagene Request-Erstellung, Annahme oder Verifikation mit Fehler, Diagnose und nächstem Schritt |
| `NICHT VERIFIZIERTE ÄNDERUNGEN` | angenommene, aber nicht bestätigte Änderung mit Grund und nächstem Schritt |
| `AUSGESCHLOSSENE ELEMENTE` | OtherGroup-Elemente mit dem Hinweis, dass sie kein Fehler sind |
| `WEITERE HINWEISE` | reine Bereinigungs- und Onboardingelemente mit ihrem nächsten Schritt |
| `REQUEST-HISTORIE` | historisch angenommene Requests als Zähler je Template |

Aktuelle Beziehungen benötigen keine Aktualisierung. Deshalb erscheinen für sie weder `Annahme`, `Verifikation`, `Endbeziehung` noch `Übergang`; diese Felder bleiben unverändert in den strukturierten Ergebnissen erhalten. Ausgeführte Änderungen zeigen dagegen Request-ID, Beziehungs-ID und `TransitionType`, und eine Änderung gilt nur dann als `Verifiziert`, wenn die bestehende Verifikation sie bestätigt.

Historische Request-IDs werden nicht mehr aufgelistet; die Request-Historie erscheint als Zähler je Template. Eine mehrdeutige historische Zuordnung erzeugt genau einen informativen Hinweis und gilt nie als aktueller Fehler. Leere Gruppen und Nullzähler erscheinen nicht. Sind ausschließlich aktuelle Beziehungen ohne ausstehende, blockierte, fehlgeschlagene, unverifizierte, übersprungene, ausgeschlossene oder beratende Arbeit vorhanden, endet die Ansicht mit `Keine Änderungen ausgeführt.` Die vollständigen Zähler, historischen Request-IDs, Beziehungs-IDs und Diagnosen bleiben in den strukturierten Ergebnissen und in der Logdatei erhalten.

#### Ausgabedetails der Option `[4]`

Die Detailansicht der Option `[4]` ist zustandsbewusst aufgebaut. Je Member erscheint zuerst die konfigurierte Identität, danach die immer sichtbaren Zähler `Current`, `Missing` und `Stale` und anschließend ausschließlich die tatsächlich belegten Gruppen. Die Zuordnung folgt allein den strukturierten Feldern `RelationshipState`, `RequestState`, `DuplicateActiveRelationships` und `TemplateEmpty`; Template-Namen und Anzeigepositionen entscheiden nie über die Gruppe.

| Gruppe | Inhalt |
|---|---|
| `AKTUELLE BEZIEHUNGEN` | bestehender Zustand je Template: Version, `Current` und die aktive Beziehungs-ID |
| `VERALTETE BEZIEHUNGEN` | Versionsübergang, Beziehungs-ID und Template-ID |
| `FEHLENDE BEZIEHUNGEN` | Zielversion, `Missing` und Template-ID |
| `AUSSTEHENDE REQUESTS` | ausschließlich tatsächlich ausstehende Requests mit Request-ID und Status `Pending` oder `DuplicatePending` |
| `VERWAISTE BEZIEHUNGEN` | `Orphan` mit Template-ID, Beziehungs-IDs und strukturiertem Grund |
| `LEERE BEZIEHUNGEN` | `Empty` mit Template-ID, Beziehungs-IDs und strukturiertem Grund |
| `ANDERE TENANT-GRUPPE` | `OtherGroup` mit Template-ID, Beziehungs-IDs und strukturiertem Grund |
| `DOPPELTE BEZIEHUNGEN` | mehrere aktive Beziehungen je Template mit allen Beziehungs-IDs |
| `UNKLARER REQUESTSTATUS` | `Unknown` mit Template-ID, Grund und Diagnose |
| `DATEN NICHT VERFÜGBAR` | `DataUnavailable` mit Template-ID, Beziehungs-IDs und strukturiertem Grund |
| `WEITERE HINWEISE` | sonstige Bewertungen, etwa ein leeres Template ohne Beziehung |
| `REQUEST-HISTORIE` | statusbewusste Zähler je Template |

Aktuelle Beziehungen zeigen ihren bestehenden Zustand. Für sie erscheinen weder `Request: None` noch der wiederholte Klassifikationsgrund `Mindestens eine aktive Beziehung verwendet Version …`; Version und Zustand tragen die Aussage bereits vollständig. Veraltete Beziehungen zeigen den Versionsübergang `v<aktuell> → v<ziel>`; der Klassifikationsgrund entfällt, weil der Übergang ihn bereits ausdrückt.

Historische Requests werden nicht mehr als vollständige ID-Listen ausgegeben. Die `REQUEST-HISTORIE` nennt je Template ausschließlich die Anzahl der Requests, deren strukturierter Status `accepted` ist. Der Zähler wird nie aus der Gesamtzahl der `RequestIds` abgeleitet: Liegen keine Request-Objekte vor, erscheint stattdessen `Request-Historie nicht eindeutig klassifizierbar`. Eine mehrdeutige historische Zuordnung erzeugt genau einen informativen Hinweis und gilt nie als aktueller Fehler.

Ausnahmebefunde behalten ihren Klassifikationszustand, ihre stabilen Template- und Beziehungs-IDs, ihren strukturierten Grund und ihre Diagnosen. Ausstehende Requests bleiben getrennt von der Historie sichtbar. Nullzähler und leere Gruppen erscheinen nicht; die vollständigen Zähler, alle Request-IDs und die Rohobjekte bleiben in den strukturierten Ergebnissen und in der Logdatei erhalten. Option `[4]` bleibt rein lesend und bietet weiterhin keine Auswahl oder Bereitstellung an.

Die Aktion `[D] Ausgabedetails` gehört ausschließlich zum interaktiven Abschlussblock von `Start-GovernanceToolkit.ps1`. Die fokussierten Einzelskripte bleiben unverändert nicht interaktiv und warten nie auf eine Eingabe. Der Fehlerdialog behält unabhängig davon seine eigene Aktion `[D] Diagnosedetails anzeigen` für technische Fehlerdiagnosen; beide Aktionen sind bewusst getrennt.

Die Zeilenbreite stammt aus dem Host. Bei umgeleiteter Ausgabe oder unbekannter Breite gelten 120 Spalten; mit der Umgebungsvariable `GOVERNANCE_CONSOLE_WIDTH` (60 bis 1000) lässt sich eine feste Breite vorgeben. Die Darstellung bleibt bei 80, 100 und 120 Spalten lesbar.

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
- Die Verwendung des Beta-Endpunkts bei der Request-Erstellung muss mit dem Service Owner abgestimmt bleiben.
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
| `Invoke-GovernanceRelationship.ps1` | breiter End-to-End-Ablauf (Onboarding und Reconciliation); siehe Abschnitt "End-to-End-Ablauf" |
| ~~`Invoke-GovernanceHandshake.ps1`~~ | **Stillgelegt.** Der frühere Kompatibilitätseinstieg; von keinem Menüpunkt, keinem anderen Skript und keiner Konfiguration aufgerufen. Über die Git-Historie wiederherstellbar |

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
