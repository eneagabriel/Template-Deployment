# Governance Relationships

Das Skript `Invoke-GovernanceHandshake.ps1` baut den Handshake zwischen einem **Master** (Governing Tenant) und einem oder mehreren **Membern** (Governed Tenants) auf und hält ihn aktuell. Ein Skript, ein Terminal, eine Engine. Es gibt kein zweites Fenster und keine Statusdateien; Tokens bleiben im Arbeitsspeicher.

```text
1. Member -> Master   Governance-Einladung senden
2. Master -> Member   je verwaltetem Template einen Governance Request senden
3. Member             Requests annehmen, je Template besteht eine aktive Beziehung
```

Die Hilfe des Skripts ist die maßgebliche Beschreibung aller Parameter: `Get-Help .\governanceRelationships\Invoke-GovernanceRelationship.ps1 -Full` (kompatibler Einstieg: `Invoke-GovernanceHandshake.ps1`).

Für die Übergabe an Atruvia enthält [ATRUVIA-FILE-AUDIT.md](./ATRUVIA-FILE-AUDIT.md) die Einordnung aller Dateien,
die Abgrenzung von Laufzeit-, Konfigurations- und Legacy-Dateien sowie die Liste der nicht in der Auslieferung
enthaltenen Entwicklungstests.

## Interaktives Governance Relationship Toolkit

Neben dem direkten End-to-End-Aufruf steht mit `Start-GovernanceToolkit.ps1` ein interaktives Operator-Menü bereit.
Das sichtbare Menü zeigt bereits die Zielarchitektur mit sieben Operationen; ausführbar sind derzeit die vollständig
validierten Operationen `[1]` bis `[6]`. Der übrige Eintrag `[7]` bleibt sichtbar, aber wirkungslos, bis sein eigener
Funktionsumfang implementiert und geprüft wurde. Gemeinsame Module liegen weiterhin unter `GovernanceToolkit\`.

```powershell
$toolkitParameters = @{
    GoverningTenantFqdn         = '6hys28.onmicrosoft.com'
    ConfigurationPath           = '.\governanceRelationships\6hys28.onmicrosoft.com'
    RoleActivationDurationHours = 4
}
.\governanceRelationships\Start-GovernanceToolkit.ps1 @toolkitParameters
```

Fehlen Master-FQDN oder Konfigurationspfad, fragt das Toolkit die Werte einmalig vor der Anmeldung ab. Der
Konfigurationsparameter darf auf die Datei `governanceRelationships.json` oder auf deren Verzeichnis zeigen. Nach der
Master-Anmeldung prüft das Toolkit zuerst aktive und berechtigte Rollen. Fehlt `-RoleActivationDurationHours` und die
ausgewählte Rolle muss tatsächlich per PIM aktiviert oder erneuert werden, erscheint erst dann die Eingabeaufforderung
`Dauer der PIM-Rollenaktivierung in Stunden [Standard: 2, Maximum: 8]:`. Ist die erforderliche oder ausgewählte
Fallback-Rolle bereits dauerhaft oder per PIM aktiv, erfolgt keine Abfrage. Zulässig sind ganze Stunden von 1 bis 8;
eine leere Eingabe bedeutet 2 Stunden. Die einmal aufgelöste Auswahl wird für weitere Master- oder Member-PIM-
Aktivierungen dieser Toolkit-Sitzung wiederverwendet. Ein per Parameter übergebener, aber aktuell nicht benötigter Wert
wird erst beim späteren Aktivierungsbedarf validiert.

Das Toolkit initialisiert anschließend die AzureApiEngine, authentifiziert den Master, stellt dessen Rolle bereit, lädt
die konfigurierte Member-Liste und zeigt erst danach die Kopfzeile mit Konto, Master, aktiver Rolle, tatsächlichem
PIM-Zeitfenster bzw. dauerhafter Zuweisung sowie Member-Anzahl und das Hauptmenü an. Member werden während des Starts
nicht angemeldet; bei passenden Operationen erfolgt ihre Auswahl und Authentifizierung unmittelbar vor ihrer
Verarbeitung, nacheinander und pro Member isoliert.

| Bereich | Sichtbarer Menüpunkt | Status |
| --- | --- | --- |
| ONBOARDING | `[1]` Invoke-GovernanceTenantOnboarding – noch nicht verwaltete Member-Tenants über den 3-Wege-Handshake onboarden | Verfügbar |
| ERMITTLUNG | `[2]` Get-GovernanceTemplate – verwaltete Governance Policy Templates und Zuweisungen anzeigen | Verfügbar |
| ERMITTLUNG | `[3]` Get-GovernanceRelationship – Governance-Beziehungen für alle oder einen bestimmten Member anzeigen; Filter: aktiv, beendet oder alle | Verfügbar |
| BEZIEHUNGSPFLEGE | `[4]` Compare-GovernanceRelationship – bestehende Beziehungen mit den aktuellen Templates vergleichen | Verfügbar |
| BEZIEHUNGSPFLEGE | `[5]` Update-GovernanceRelationship – fehlende oder veraltete Beziehungen aktualisieren | Verfügbar |
| BEREINIGUNG | `[6]` Remove-GovernanceRelationshipCandidate – verwaiste oder leere Beziehungen nach Bestätigung beenden | Verfügbar |
| BEREINIGUNG | `[7]` Remove-GovernanceRelationship – eine oder alle aktiven Beziehungen eines Members nach Bestätigung beenden | In Vorbereitung |

Die Auswahl eines verbleibenden geplanten Eintrags (derzeit nur `[7]`) zeigt nur den Informationsdialog `FUNKTION IN VORBEREITUNG`; sie startet kein
Fachskript, authentifiziert keinen Member, sendet keine Graph-Anfrage, erzeugt kein Fachobjekt und ruft keinen
Completion-Block auf. Nach `[H]` erscheint der standardisierte `HAUPTMENÜ`-Trenner.

### Übergangskompatibilität für direkte `-Action`-Aufrufe

Historische direkte Werte `-Action 3` bis `-Action 11` bleiben vorübergehend mit ihrer bisherigen Bedeutung
verfügbar. Sie sind ausdrücklich **nicht** mit den neuen sichtbaren Menüpositionen gleichzusetzen:

| Direkter Wert | Historisches Verhalten |
| --- | --- |
| `3` | `Get-GovernanceRelationship.ps1` für alle Beziehungen |
| `4` | `Get-GovernanceRelationship.ps1` für einen Member |
| `5` | `Compare-GovernanceRelationship.ps1` |
| `6` | `New-GovernanceRelationshipRequest.ps1` |
| `7` | `Approve-GovernanceRelationshipRequest.ps1` |
| `8` | `Find-GovernanceRelationshipCandidate.ps1` |
| `9` | `Remove-GovernanceRelationshipCandidate.ps1 -LegacyCandidateTermination` (historischer Pfad mit unverändertem Ergebnisvertrag) |
| `10` | `Invoke-GovernanceRelationship.ps1` für einen Member |
| `11` | `Invoke-GovernanceRelationship.ps1` für alle Member |

Das interaktive Menü und der direkte Legacy-Dispatcher sind technisch getrennt. Die sichtbaren Nummern
`[1]` bis `[7]` werden deshalb niemals lediglich wegen übereinstimmender Ziffern an diese alten Handler geroutet.
Sie werden einzeln aktiviert, sobald Audit, Implementierung, Offline-Tests und Live-Validierung abgeschlossen sind.
Insbesondere startet die sichtbare Option `[6]` nie die historische Request-Erstellung `-Action 6`; die historische
Direktaktion `-Action 9` übergibt dagegen ausdrücklich `-LegacyCandidateTermination` und behält Ablauf und Ergebnis
(`Member`, `Status`, `Terminated`, `Failed`, `Skipped`, `Declined`, `Message`) unverändert.

> Im weiteren Verlauf dieses Dokuments beschreiben Erwähnungen historischer Operationen `[3]` bis `[11]` die direkten
> Legacy-`-Action`-Werte, sofern sie nicht ausdrücklich als „sichtbare geplante Menüoperation“ bezeichnet sind.

### Fokussierte Template-Ermittlung über Option [2]

Option `[2]` arbeitet ausschließlich im Master-Tenant. Sie liest die paginierte Graph-Sammlung
`GET /v1.0/directory/tenantGovernance/governancePolicyTemplates` genau einmal, schließt das Template mit der ID
`default` aus und klassifiziert lokal nur die verwalteten Namensmuster
`Bnk-Tier<n>-<nn>`, `Atr-Tier<n>-<nn>` und `Rss-Tier<n>-<nn>`. Andere Namen und unbekannte Tenant-Gruppenpräfixe
gehören nicht zum Ergebnis.

Direkte, unpräfixierte Ermittlung benötigt keine Konfigurationsdatei:

```powershell
$templates = .\governanceRelationships\Get-GovernanceTemplate.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com'
```

`-ConfigurationPath` ist weiterhin erforderlich, wenn genau ein `-GovernedTenantFqdn` über seine konfigurierte
Tenant-Gruppe auf ein Präfix abgebildet werden soll. `-Prefix` und `-GovernedTenantFqdn` sind nicht kombinierbar; mehr
als ein Member-FQDN wird abgelehnt. Das interaktive Toolkit benötigt weiterhin den Konfigurationspfad beim Start,
weil die übrigen Menüoperationen ihn verwenden.

Die direkte strukturierte Ausgabe behält die bisherigen Felder und ergänzt `Description`, den Verfügbarkeitszustand
und eine Diagnosebegründung für beide Zuweisungssammlungen sowie `OriginalObject`:

```text
Id, DisplayName, Description, Version, Tier, Part, RoleCount, ApplicationCount,
delegatedAdministrationRoleAssignments, multiTenantApplicationsToProvision,
RoleAssignmentsAvailable, RoleAssignmentsState, RoleAssignmentsIssue,
ApplicationAssignmentsAvailable, ApplicationAssignmentsState, ApplicationAssignmentsIssue,
OriginalObject
```

Die verschachtelten Rollen- und Anwendungsobjekte werden nicht reduziert. Eine gelieferte leere Sammlung bleibt eine
gültige leere Liste; eine fehlende oder ungültige Eigenschaft wird als nicht verfügbar dargestellt und diagnostiziert.
Ein verwaltet benanntes Template ohne gültige ID wird nicht als normales Ergebnis zurückgegeben.

Der direkte Aufruf verwendet für die Graph-Autorisierung den eng gefassten
`TenantGovernance-PolicyTemplate.Read.All`-Scope samt den für die PIM-Rollenprüfung notwendigen Berechtigungen und
prüft keinen Settings-, Invitation-, Relationship- oder Request-Endpunkt. Die bereits gestartete interaktive
Toolkit-Sitzung behält ihre gemeinsame Scope-Union. Eine tatsächlich notwendige PIM-Selbstaktivierung bleibt eine
zustandsändernde Vorbereitung des Master-Kontexts; die Governance-Template-Daten selbst werden nur gelesen.

Der direkte und der nicht-interaktive `-Action 2`-Aufruf geben die strukturierten Template-Objekte über die Pipeline
zurück. Der interaktive Menüablauf formatiert sie einmal und unterdrückt anschließend die automatische Rohdarstellung.

### Fokussierte Beziehungsinventur über Option [3]

Die sichtbare Option `[3]` ist eine rein lesende Master001-Inventur. Vor dem ersten Graph-Aufruf fragt sie lokal den
Beziehungsumfang (`Alle konfigurierten Member` oder genau ein konfigurierter Member) und anschließend `Active`,
`Terminated` oder `All` ab. Die Member-Auswahl ist nummeriert und verwendet ausschließlich die Konfigurationsreihenfolge;
beliebige FQDNs können in diesem Untermenü nicht eingegeben werden. H in der Memberliste führt zum Umfangsmenü zurück;
H in Umfang oder Filter kehrt mit dem standardisierten Hauptmenü-Trenner zurück.

`Alle konfigurierten Member` liest die Master-Partnersicht einmal und filtert lokal ausschließlich Beziehungen, deren
`governedTenantId` zu einem konfigurierten Member gehört. Beziehungen mit unbekannten oder zukünftigen Statuswerten
bleiben bei `All` erhalten. Beziehungen unkonfigurierter Tenants werden aus der finalen Standardansicht ausgeschlossen.
Die historische direkte Gesamtsicht bleibt ohne diesen Opt-in-Filter erreichbar.

Die normalisierte Menüausgabe verwendet je konfiguriertem Member die stabile Felderstruktur:

```text
RelationshipId, Status, DisplayName, GovernedTenantId, GovernedTenantName,
MemberName, MemberTenantFqdn, PolicyTemplateId, PolicyTemplateDisplayName,
PolicyTemplateVersion, CreatedDateTime, RelationshipType,
DelegatedRoleSnapshot, ApplicationSnapshot, OriginalObject
```

`OriginalObject` enthält das unveränderte Graph-Objekt einschließlich unbekannter zukünftiger Eigenschaften. Historische
direkte Aufrufe von `Get-GovernanceRelationship.ps1` sowie direkte Legacy-Aktionen 3 und 4 behalten standardmäßig ihre
bisherigen rohen Graph-Objekte. Der finale Menühandler aktiviert den neuen Vertrag opt-in über `-InventoryContract`.

Direkte Beispielsätze:

```powershell
# Historische gesamte Master-Sicht; rohe Graph-Objekte
$all = .\governanceRelationships\Get-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com' `
    -RelationshipStatus All

# Historische Einzel-Member-Sicht
$one = .\governanceRelationships\Get-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\6hys28.onmicrosoft.com' `
    -GovernedTenantFqdn 'm365x61557987.onmicrosoft.com' `
    -RelationshipStatus Active
```

Direkte Aufrufe benötigen für die Beziehungsabfrage `TenantGovernance-Relationship.Read.All`, die PIM-Rollenprüfung
und nur die Policy-Template-Leseberechtigung, wenn Template-Anzeigenamen aufgelöst werden. Sie verwenden keine
Settings-, Invitations- oder Requests-Leseprobe. Die interaktive Operation wiederverwendet ausschließlich die
existierende Master-Sitzung, führt keine Member-Anmeldung und ändert weder Beziehungen noch Konfiguration.

### Read-only Beziehungswartung über Option [4]

Die sichtbare Option `[4]` vergleicht den Sollstand der verwalteten Templates mit Beziehungen und Requests ausschließlich
in Master001. Im Untermenü kann entweder der gesamte konfigurierte Member-Bestand bewertet oder genau ein bereits
onboardeter Member gewählt werden. Die Einzelauswahl bietet nur Member mit mindestens einer aktiven Beziehung an. Weder
die Auswahl noch die Auswertung meldet einen Member an oder verändert Beziehungen, Requests, Einladungen oder Konfiguration.

Die Master-Beziehungssammlung wird einmal gelesen und sowohl für die Onboarding-Eignung als auch für die folgende
Klassifikation wiederverwendet. Verwaltete Templates aller benötigten Präfixe werden gemeinsam in genau einem paginierten
Inventar geladen; Requests werden höchstens einmal je ausgewähltem Member gelesen. Der Vergleich setzt keine separaten
Assignment-, Beziehungs- oder Request-Detailabfragen ab.

Die Memberebene unterscheidet `Maintenance`, `InitialOnboardingRequired`, `PendingOnboarding` und `Failed`. Innerhalb
eines Maintenance-Members bleiben Beziehungszustand und Requestzustand orthogonal:

- Beziehung: `Current`, `Missing`, `Stale`, `Empty`, `DataUnavailable`, `Orphan` oder `OtherGroup`
- Request: `None`, `Pending`, `DuplicatePending` oder `Unknown`

Aktive Beziehungsduplikate und gleichzeitig ausstehende Requestduplikate bleiben mit sämtlichen IDs sichtbar. Eine gelieferte
leere Zuweisungsliste wird als `Empty` bewertet; eine fehlende oder ungültige Sammlung bleibt `DataUnavailable` und wird
nicht als leeres Template ausgegeben. Das zusätzliche Ergebnisobjekt behält die ursprünglichen Template-, Beziehungs- und
Requestobjekte bei der Bewertung. Bestehende legacy Felder `Reconciliation`, `Mode` und `Error` bleiben erhalten.

Der strukturierte Zusatzvertrag enthält unter anderem:

```text
AssessmentState, AssessmentReason, MaintenanceEligible, Counts, Assessments,
Diagnostics, StartedAt, CompletedAt, Duration
```

Je Template-Bewertung werden unter anderem Template- und Beziehungs-IDs, Request-IDs, ausgewählte Version, Duplikatkennzeichen,
Assignment-Verfügbarkeit, Rohobjekte, `RelationshipState`, `RequestState`, `ActionRequired`, Begründung und Diagnostik
zurückgegeben. Die Member-Identität bleibt dabei in `MemberName`, `MemberTenantFqdn` und `MemberTenantId` getrennt.
Der Anzeigename wird ausschließlich aus der geladenen Konfiguration ermittelt; die Tenant-ID ist der bevorzugte,
der FQDN der fallunabhängige Fallback-Schlüssel. Fehlt der konfigurierte Anzeigename, bleibt `MemberName` leer und die
Konsole zeigt den FQDN genau einmal. Sie verwendet Graph-Anzeigenamen, Tenant-IDs oder Arraypositionen niemals, um einen
freundlichen Namen zu erfinden. Identitätsindizes werden einmal pro Vergleichslauf aufgebaut.

Die sichtbare Konsole gibt keine Rohobjekte aus, sondern zeigt Gesamtzahlen, Memberübersicht,
Handlungsbedarf, Onboarding, ausstehendes Onboarding und Fehler getrennt an. Einzelauswahl und Completion verwenden den
freundlichen Namen, wenn er vorhanden und vom FQDN verschieden ist.

Der fokussierte Direktaufruf ohne `-AssessmentContract` bewahrt den bisherigen `-Action 5`-Vergleich und dessen
`Reconciliation`-Darstellung. Der sichtbare Menühandler aktiviert den neuen Vertrag opt-in:

```powershell
$assessment = .\governanceRelationships\Compare-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\6hys28.onmicrosoft.com' `
    -AssessmentContract
```

Der direkte Assessment-Aufruf fordert ausschließlich `TenantGovernance-Relationship.Read.All`,
`TenantGovernance-Request.ReadWrite.All` und `TenantGovernance-PolicyTemplate.Read.All` sowie die PIM-Grundscopes an. Er
prüft weder `/tenantGovernance/settings` noch Einladungen. Eine Einladung kann deshalb nur über die vorhandene Option
`[1]` vollständig als Onboarding-Status validiert werden; Option `[4]` kennzeichnet `PendingOnboarding` anhand des im
Master sichtbaren, noch gültigen Initial-Requests. Die interaktive Toolkit-Startsitzung behält ihre gemeinsame Scope-Union,
weil sie vor der Menüauswahl für alle verfügbaren Operationen angemeldet wird.

### Fokussierte Beziehungsaktualisierung über Option [5]

Option `[5]` verarbeitet ausschließlich bereits onboardete Maintenance-Member mit `Missing`- oder `Stale`-Beziehungen.
Sie verwendet ein frisches Assessment aus Option `[4]`, klassifiziert daraus aber einen eigenständigen, schreibgeschützten
Update-Plan. Onboarding, ausstehende Initial-Requests, Einladungen, `Orphan`/`Empty`-Bereinigung, `OtherGroup` und
Terminierung werden nicht übernommen. Sie bleiben Onboarding- oder Bereinigungsarbeit; `OtherGroup` wird als
ausgeschlossen (`Excluded`) ausgewiesen und weder verändert noch als blockiert gezählt.

Direktes WhatIf für alle konfigurierten Member:

```powershell
$update = .\governanceRelationships\Update-GovernanceRelationship.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\6hys28.onmicrosoft.com' `
    -WhatIf
```

`-GovernedTenantFqdn` grenzt den direkten Lauf auf genau einen konfigurierten Member ein. Ohne `-WhatIf` wird der Plan
vor dem ersten POST mit `[F] Fortfahren` oder `[A] Abbrechen` bestätigt. `-Confirm:$false` ist die explizite
Automatisierungsfreigabe für Plan- und Request-Bestätigungen. `-WhatIf` erzeugt den Plan und die `PendingApproval`-Ergebnisse,
meldet aber keinen Member an und sendet keinen Graph-Schreibzugriff.

Ein Pending Request ist nur dann wiederverwendbar, wenn Request-ID, Master-Tenant-ID, Member-Tenant-ID, Template-ID,
Status `pending`, gültige künftige Ablaufzeit und Snapshot-Version eindeutig zur Desired-Version passen. Mehrere gültige
Requests, eine widersprüchliche Version oder aktuell nicht verfügbare Identitätsdaten blockieren das Item. Bereits
angenommene Requests sind Historie und blockieren keine neue Request-Erstellung; nur ein angenommener Request der
Zielversion innerhalb des Verifikationsfensters, dem noch keine Beziehung zugeordnet werden kann, wird zuerst gegen die
aktive Beziehung verifiziert, sodass kein doppelter POST entsteht.
`Current` mit noch offenem passendem Request wird ebenfalls blockiert, niemals automatisch angenommen.

Für `Missing` wird genau ein Request angelegt oder wiederverwendet. Für `Stale` bleibt zusätzlich die eindeutige
Baseline-Beziehungs-ID Teil des Plans. Nach Annahme wird die Beziehung im Master gebündelt verifiziert:

- dieselbe Stale-Beziehungs-ID besitzt die gewünschte Version; oder
- die alte Stale-ID ist nicht mehr aktiv und genau eine neue aktive Beziehung besitzt die gewünschte Version.

Mehrere finale aktive Beziehungen für dasselbe Template sind `DuplicateActiveRelationships`, nie ein Erfolg.

Die Annahme verwendet ausschließlich die Request-IDs des freigegebenen Plans. Unabhängige Requests desselben Members werden
nicht angezeigt oder angenommen. `[A] Ja, alle` und `[K] Nein, keine` gelten nur innerhalb des aktuellen Member-Batches
und werden vor dem nächsten Member zurückgesetzt. `[S]` stoppt dagegen die gesamte verbleibende Annahme des Update-Laufs;
bereits angenommene Items werden weiterhin verifiziert. Fehler, Ablehnungen und Blockierungen eines Items verhindern nicht
die sichere Verarbeitung unabhängiger weiterer Items.

Der strukturierte Membervertrag enthält unter anderem:

```text
UpdateRunId, MemberName, MemberTenantFqdn, MemberTenantId, AssessmentState,
MaintenanceEligible, Status, UpdatesRequired, PendingRequestsFound,
RequestsCreated, RequestsAccepted, RequestsSkipped, RequestsStillPending,
RelationshipsVerified, AcceptedUnverified, BlockedItems, ExcludedItems,
IgnoredOtherGroup, PlanConsistent, Error, Diagnostics, AuthenticationIdentity,
StartedAt, CompletedAt, Duration, Items
```

Jedes Item hält Baseline, Request-ID/API-Version/Snapshot-Version, Creation-, Acceptance- und Verification-Status sowie
finale Beziehungsobjekte, IDs und Versionen getrennt. Ergebnisstatus sind unter anderem `Current`, `Updated`, `PendingApproval`,
`PartiallyUpdated`, `Skipped`, `Blocked` und `Failed`. Ein reiner `Orphan`/`Empty`-Bestand allein wird als No-change
behandelt; die eigentliche Bereinigung bleibt Option `[6]`. Ausgeschlossene `OtherGroup`-Elemente zählen ebenfalls als
No-change und verhindern den Status `Current` nicht.

#### Nachvollziehbarer Plan und nachvollziehbares Ergebnis

Vor `[F] Fortfahren` zählt der Plan jedes betroffene Member- und Template-Element einzeln auf. Jede Memberzeile zeigt die
von Option `[4]` aufgelöste, konfigurierte Identität (`Name | FQDN`, ohne Namen nur einmal den FQDN). Darunter erscheinen
`Missing`, `Stale`, `Pending` und `Blockiert` des Members sowie jedes ausführbare, blockierte, nur zu bereinigende oder nur
zu onboardende Element mit Zustand, Version (`1 → 2` beziehungsweise `Keine aktive Beziehung → 2`), Aktion,
wiederverwendetem Request und Ausgangsbeziehung. Ein blockiertes Element zeigt den strukturierten `Grund`, jede
`Diagnose` und den nächsten Schritt; ein Grund wird nie vermutet. Aktuelle Elemente erscheinen nur als Zähler.

Jedes Plan-Item trägt zusätzlich zu den bestehenden Feldern:

```text
UpdateItemId, MemberName, MemberTenantFqdn, MemberTenantId, TemplateId,
TemplateDisplayName, DesiredVersion, InitialRelationshipState, InitialRequestState,
InitialRelationshipIds, InitialRelationshipVersions, Action, PlanState, PlanCategory,
Blocked, BlockReason, RequestId, RequestApiVersion, RequestSnapshotVersion,
TransitionType, Diagnostics, Template, Relationships, Requests, RequestState,
PendingRequests, ConflictingPendingRequests, AcceptedRequestHistory,
RejectedRequestHistory, ExpiredRequestHistory, OtherCompletedRequestHistory,
UnknownStatusRequests, AcceptedRequestIds, AcceptedRequestCount,
AcceptedRequestVersions, AcceptedRequestCreatedDateTimes,
AcceptedRequestCompletionDateTimes, AcceptedRequestCorrelationStates,
AcceptedRequestLifecycleStates, RequestLifecycleState, LifecycleCorrelation,
CorrelatedRelationshipIds, RequestHistoryNotes
```

`PlanState` friert den Zustand zum Planungszeitpunkt ein; `State` beschreibt weiterhin den aktuellen Lebenszyklus.
`PlanCategory` ordnet jedes Element genau einer Kategorie zu: `Request neu erforderlich`, `Request vorhanden und
wiederverwendbar`, `Keine Änderung erforderlich`, `Ausgeschlossen`, `Blockiert`, `Nur Bereinigung`, `Nur Onboarding`
oder `Fehlgeschlagen`. `Blocked` und `BlockReason` beschreiben nach Abschluss den finalen Zustand.
`InitialRequestState` bleibt der unveränderte Requestzustand aus Option `[4]`; `RequestState` ist der statusbewusste
Zustand von Option `[5]`, der ausschließlich aus aktuell ausstehenden Requests entsteht.

Alle Gesamt- und Memberzähler des Plans stammen aus derselben `Items`-Sammlung, die auch die Ausführung verarbeitet.
`Blockierte Member` sind Member, bei denen mindestens ein Element blockiert ist und kein Element sicher ausgeführt werden
kann. `Blockierte Elemente` zählt jedes blockierte Template-Element aller Member. Ein Member mit einem ausführbaren und
einem blockierten Element ist daher kein blockierter Member, erhöht aber `Blockierte Elemente`. Plan, Ergebnis und
Abschlussblock verwenden ausschließlich diese beiden Bezeichnungen. Im Ergebnis zählt `Blockierte Member` die Member mit
finalem Status `Blocked`.

Vor `[F]` prüft das Toolkit die Plan-Konsistenz: Summen der Member-Items gegen Gesamtzähler, im Planer gespeicherte
`UpdatesRequired`, `PendingRequestsFound`, `BlockedItems` und `ExcludedItems` gegen die Item-Zustände, Member-Identität
jedes Items gegen seinen Memberplan sowie Template-ID, Desired-Version, Tenant-ID und eindeutige `UpdateItemId` jedes
ausführbaren Elements. Zusätzlich gelten die Request-Invarianten: Ein neuer Request ist nur ohne gültige,
widersprüchliche oder unklare Pending Requests und ohne offene Verifikation eines angenommenen Requests zulässig, eine
Wiederverwendung nur mit genau einem gültigen Pending Request und eine reine Verifikation nur bei
`AcceptedAwaitingVerification`. Ist der Plan inkonsistent, wird `[F]` nicht angeboten, kein Member angemeldet und keine
Graph-Schreibanforderung gesendet. Jeder Member endet mit `Status = Failed`, `PlanConsistent = $false` und sicheren
`PlanConsistency`-Diagnosen mit IDs und Eigenschaftsnamen.

Das Ergebnis zeigt unter `BEZIEHUNGSÜBERGANG` je ausgeführtem Element Member, Template, Zielversion, Ausgangsbeziehung,
Endbeziehung und Übergang sowie unter `BLOCKIERTE ELEMENTE` je blockiertem Element Member, Template, Zustand, Grund,
Diagnose und nächsten Schritt. `TransitionType` wird ausschließlich aus der bereits erfassten Baseline- und Endevidenz
abgeleitet und ändert keine Verifikationsregel:

| TransitionType | Bedingung | Anzeige |
| --- | --- | --- |
| `InPlaceUpdated` | genau eine Baseline- und eine End-ID, beide gleich; Baseline-Version ungleich, Endversion gleich der Zielversion | Im vorhandenen Beziehungsobjekt aktualisiert |
| `CreatedNewRelationship` | keine Baseline-ID, genau eine End-ID mit Zielversion | Neue Beziehung erstellt |
| `ReplacedRelationship` | eine Baseline- und eine abweichende End-ID mit Zielversion; die alte ID ist nicht mehr aktiv | Beziehung ersetzt |
| `Unchanged` | Baseline- und End-ID sowie Version identisch | Keine Änderung festgestellt |
| `DuplicateFinalRelationships` | mehr als eine aktive Endbeziehung für das Template | Mehrere aktive Endbeziehungen festgestellt |
| `Unverified` | Endevidenz fehlt oder ist nicht eindeutig | Übergang nicht verifiziert |

Nicht ausgeführte Elemente behalten einen leeren `TransitionType`. In-place-Verhalten wird nie angenommen.

#### Request-Identität, ausstehende Arbeit und angenommene Historie

Option `[5]` trennt die **Identität** eines Requests strikt von seiner **Lebenszyklus-Zuordnung** zu einer Beziehung.
Gelesen werden ausschließlich die in Microsoft Graph v1.0 dokumentierten Eigenschaften. Jeder normalisierte Request trägt
`RequestId`, `GoverningTenantId`, `GovernedTenantId`, `PolicyTemplateId`, `PolicyTemplateVersion`, `RequestType`,
`RequestStatus`, `CreatedDateTime` (`requestDateTime`), `AcceptedDateTime`, `ExpirationDateTime`,
`ResultingRelationshipId` und `OriginalObject`; jede Beziehung `RelationshipId`, `GoverningTenantId`, `GovernedTenantId`,
`PolicyTemplateId`, `PolicyTemplateVersion`, `RelationshipStatus`, `CreatedDateTime` (`creationDateTime`) und
`OriginalObject`. Graph dokumentiert für Requests weder einen Request-Typ noch einen Annahmezeitpunkt noch eine Referenz
auf die entstandene Beziehung; `RequestType` und `ResultingRelationshipId` bleiben deshalb leer und `AcceptedDateTime`
bleibt `$null`. Anzeigenamen, Rollen, Rollenkombinationen, Anwendungen, Berechtigungen, Beschreibungen,
Array-Positionen, Konsolentext und Zeitstempel allein begründen niemals eine Identität.

Je Update-Lauf wird der Master-Beziehungsbestand aller Status genau einmal gelesen (oder aus dem Menühandler übernommen)
und gemeinsam mit den bereits gelesenen Requests einmal indiziert: `RequestById`, `RelationshipById`,
`RequestsByMemberTemplateVersionStatus` (Master-Tenant-ID, Member-Tenant-ID, Template-ID, Version, Status) und
`RelationshipsByMemberTemplateVersionStatus` (Master-Tenant-ID, Member-Tenant-ID, Template-ID, Version, Status).
GUIDs, IDs und Status werden kanonisch kleingeschrieben; zusammengesetzte Schlüssel entstehen nur aus gültigen
Tenant-GUIDs und vorhandenen Template-IDs. Requests mit fehlender oder fremder Tenant-Identität bleiben über den
Lesekontext ihres Members erreichbar und werden dort als `Unknown` beziehungsweise Konflikt bewertet.

Je Member und Template werden die Requests explizit aufgeteilt:

| Menge | Inhalt |
| --- | --- |
| `PendingRequests` | Status `pending`, Ablaufzeit vorhanden und in der Zukunft, Master-, Member-Tenant-ID, Template-ID und Zielversion passen |
| `ConflictingPendingRequests` | aktuell ausstehende Requests mit abweichender Zielversion oder fremder Tenant-ID |
| `AcceptedRequestHistory` | Status `accepted` mit passender Tenant- und Template-Identität (jede Version) |
| `RejectedRequestHistory` | Status `rejected` |
| `ExpiredRequestHistory` | Status `expired` oder Pending Request mit abgelaufener Ablaufzeit |
| `OtherCompletedRequestHistory` | von Option `[4]` anerkannte, nicht dokumentierte Endstatus `canceled`, `cancelled`, `failed` |
| `UnknownStatusRequests` | fehlender oder unbekannter Status sowie Pending Requests ohne Request-ID, Tenant-ID oder Ablaufzeit |

Nur diese Pending-Mengen bestimmen `RequestState`: kein gültiger Pending Request ergibt `None`, genau einer `Pending`
(Wiederverwendung), mehrere `DuplicatePending`, ein abweichender `ConflictingPending` und ein unklarer `Unknown`.
Angenommene, abgelehnte und abgelaufene Requests zählen nie als `Pending`, `ExistingPending`, `DuplicatePending`,
`ConflictingPending`, `RequestsStillPending` oder `BlockedItems`. Ein historischer angenommener Request verhindert deshalb
keine neue Request-Erstellung für ein `Missing`-Template: Er belegt nur, dass früher eine Beziehung angefordert wurde,
deren Ergebnis inzwischen wieder beendet sein kann. Ein echter Pending-Konflikt meldet:
„Ein aktuell ausstehender Governance-Request stimmt bei Tenant, Template oder Zielversion nicht mit dem geplanten Update
überein.“

Angenommene Requests werden nur zur Nachvollziehbarkeit Beziehungen zugeordnet:

- Liefert ein Request eine `ResultingRelationshipId`, ist diese direkte Referenz maßgeblich (`DirectReference`); die
  Beziehung muss Master-, Member-Tenant-ID, Template-ID und Version des Requests tragen. Eine beendete Zielbeziehung
  macht den Request zu reiner Historie (`HistoricalAcceptedTerminated`).
- Ohne direkte Referenz werden alle stabilen Dimensionen verwendet (Master-Tenant-ID, Member-Tenant-ID, Template-ID,
  Version, Status `accepted`). Zusätzlich darf die Beziehung nicht vor dem Request erstellt worden sein; mangels
  Annahmezeitpunkt dient `requestDateTime` als frühestmöglicher Annahmezeitpunkt. Der Zeitstempel ist nur eine
  Zusatzbedingung. Genau eine Beziehung für genau einen Request ergibt `CorrelatedByStableDimensions`.
- Kommen mehrere Requests oder Beziehungen in Frage, lautet die Zuordnung `CorrelationAmbiguous`. Es wird nie behauptet,
  dass ein bestimmter Request eine bestimmte Beziehung erzeugt hat; die Historie wird nur protokolliert.

Ein kürzlich angenommener Request kann noch auf seine Beziehung warten. Das dokumentierte Verifikationsfenster beträgt
`$script:MaintenanceAcceptedVerificationWindowMinutes = 60` Minuten. Nur ein angenommener Request der Zielversion, dessen
`requestDateTime` höchstens 60 Minuten zurückliegt, dem keine aktive oder beendete Beziehung zugeordnet werden kann und der
keine direkte Referenz besitzt, wird `AcceptedAwaitingVerification`: Option `[5]` legt dann keinen neuen Request an und
nimmt auch keinen weiteren Pending Request an, sondern verifiziert die Zielbeziehung gebündelt im Master. 60 Minuten decken
einen vorherigen Lauf mit PIM-Aktivierung, Member-Anmeldung, Annahme und dem Standard-Verifikationszeitlimit von 10
Minuten ab. Requests früherer Tage oder unabhängiger Läufe bleiben Historie und erhalten keine Propagationswartezeit.

`RequestLifecycleState` ist je Item `None`, `HistoricalAccepted` oder `AcceptedAwaitingVerification`; je Request stehen
`HistoricalAcceptedActive`, `HistoricalAcceptedTerminated`, `HistoricalAccepted` oder `AcceptedAwaitingVerification` in
`AcceptedRequestLifecycleStates`. `LifecycleCorrelation` fasst die Zuordnungen aller angenommenen Requests des Items
zusammen und nennt die erste vorkommende in der Rangfolge `CorrelationAmbiguous`, `DirectReferenceMismatch`,
`DirectReferenceUnresolved`, `NotCorrelated`, `CorrelatedByStableDimensions`, `DirectReference`; ohne angenommene
Requests lautet sie `None`. Eine direkte Referenz, deren Beziehung im Bestand nicht sichtbar ist
(`DirectReferenceUnresolved`), bleibt Historie mit Diagnose und startet kein Verifikationsfenster.

Der Plan zeigt zusätzlich je betroffenem Template den Abschnitt `REQUEST-HISTORIE` mit der Anzahl angenommener
historischer und aktuell ausstehender Requests, höchstens fünf angenommenen Request-IDs und Hinweisen. Einzelne
historische Requests erscheinen nur mit `-Diagnostic` als Detailzeilen; Tokens, Header und Geheimnisse werden nie
ausgegeben. Der live beobachtete Zustand eines Members mit zwei angenommenen und später beendeten `Bnk-Tier0-01`-Requests
der Zielversion 4 ohne aktive Beziehung und ohne gültigen Pending Request wird damit korrekt geplant:

```text
Bnk-Tier0-01
  Zustand:          Missing
  Version:          Keine aktive Beziehung → 4
  Requestzustand:   None
  Aktion:           Request neu erforderlich

  REQUEST-HISTORIE
  Angenommene historische Requests: 2
  Aktuell ausstehende Requests:     0
```

`OtherGroup` bleibt unverändert und wird mit `PlanCategory = Ausgeschlossen` und der Aktion
`Keine Änderung durch Option [5]` ausgewiesen. Ausgeschlossene Elemente zählen als `ExcludedItems` und
`IgnoredOtherGroup`, nie als blockiertes Element und nie als Grund für einen blockierten Member. `Orphan` bleibt
`Nur Bereinigung über Option [6]`, erzeugt keinen Request und wird durch Option `[5]` nicht verändert.

Der fokussierte Master-Aufruf verwendet ausschließlich die Scopes
`TenantGovernance-Relationship.Read.All`, `TenantGovernance-Request.ReadWrite.All` und
`TenantGovernance-PolicyTemplate.Read.All` sowie die nötigen PIM-Scopes. Ein betroffener Member benötigt nur
`TenantGovernance-Request.ReadWrite.All` und die vorhandene Governance-Rolle; Invitation- und Relationship-Schreibscopes
werden nicht angefordert. `/directory/tenantGovernance/settings` wird nicht geprüft. Die bestehende interaktive
Toolkit-Anmeldung behält dagegen vorläufig ihre gemeinsame Scope-Union.

Option `[5]` ändert weder die historischen direkten Werte `-Action 5`, `-Action 6`, `-Action 7`, `-Action 10` oder
`-Action 11` noch deren bestehende Ausgabe- und Bestätigungssemantik.

### Fokussierte Bereinigung über Option [6]

Option `[6]` (`Remove-GovernanceRelationshipCandidate.ps1`) beendet ausschließlich nachweislich sichere verwaiste
(`Orphan`) oder leere (`Empty`) Governance-Beziehungen: jede Beziehung einzeln, unmittelbar vorher per exakter ID erneut
geprüft und erst nach der getippten Bestätigung ihrer ersten 8 ID-Zeichen. Option `[6]` onboardet keinen Member, legt
keine Requests an, nimmt keine an, aktualisiert keine `Missing`- oder `Stale`-Beziehung, ändert
`governanceRelationships.json` nicht, entfernt keinen Member aus der Konfiguration und beendet nie beliebige oder alle
Beziehungen eines Members. Kandidaten werden nie über Namen, Rollen, Anwendungen, Zeitstempel oder Textähnlichkeit
bestimmt, sondern ausschließlich über Beziehungs- und Template-IDs.

Ablauf eines Laufs:

1. **Assessment.** Im Master entsteht genau ein frisches Assessment aus Option `[4]`
   (`Invoke-GovernanceMaintenanceAssessment`) mit einem vollständigen Template-, Beziehungs- und Request-Inventar. Ein
   Lesefehler beim Template- oder Beziehungsinventar beendet den Lauf vor jeder Planfreigabe und jeder Mutation.
2. **BEREINIGUNGSPLAN.** Der rein lesende Plan (`New-GovernanceRelationshipCleanupPlan`) ordnet jede bewertete Beziehung
   genau einer Kategorie zu (`Candidate`, `Excluded`, `Blocked`, `NotApplicable` oder `Failed`) und zeigt jeden Kandidaten
   mit Beziehungs-ID, Template-ID, Version, Status, `createdType`, Erstellungszeit, Begründung und Entfernungsumfang,
   jedes blockierte Element mit konkretem `Grund`, `Code` und nächstem Schritt sowie jedes ausgeschlossene Element mit
   `Keine Änderung durch Option [6]`. Eine interne Konsistenzprüfung vergleicht Member-Zähler, Items und die tatsächlich
   angezeigten Elemente; bei einer Abweichung entfallen `[F]`, jede Member-Anmeldung und jeder PATCH.
3. **Planfreigabe.** `[F] Mit Einzelbestätigungen fortfahren` erlaubt ausschließlich Member-Anmeldung, Revalidierung und
   Einzelbestätigung; `[F]` beendet keine Beziehung. `[A] Abbrechen` beendet den Lauf ohne Anmeldung und ohne Änderung.
4. **MEMBER-AUTHENTIFIZIERUNG.** Nur Member mit offenen Kandidaten werden angemeldet, strikt nacheinander und je Member
   genau einmal. Ein Anmeldefehler betrifft nur diesen Member; die übrigen Member laufen weiter.
5. **KANDIDAT PRÜFEN**, **AUSWIRKUNGEN**, **BEENDIGUNG BESTÄTIGEN**, **BEZIEHUNG BEENDEN**, **BEENDIGUNG PRÜFEN** je Kandidat.
6. **BEREINIGUNGSERGEBNIS** mit Member- und Kandidatenzählern und gruppierten Ergebniszeilen.

Direkter Aufruf, nur Plan (keine Member-Anmeldung, kein PATCH):

```powershell
$cleanup = .\governanceRelationships\Remove-GovernanceRelationshipCandidate.ps1 `
    -GoverningTenantFqdn '6hys28.onmicrosoft.com' `
    -ConfigurationPath '.\governanceRelationships\6hys28.onmicrosoft.com' `
    -GovernedTenantFqdn 'm365b494960.onmicrosoft.com' `
    -WhatIf
```

Ohne `-GovernedTenantFqdn` bewertet das Skript alle konfigurierten Member. `-RelationshipId` grenzt optional auf bereits
ermittelte Kandidaten ein; nicht ausgewählte Kandidaten erscheinen als `Excluded` mit `NotSelected`, und eine andere
Beziehung wird dadurch nie beendbar. Im Toolkit fragt Option `[6]` zuerst den `BEREINIGUNGSUMFANG` ab:
`[1] Alle Member mit Bereinigungskandidaten`, `[2] Einen bestimmten Member auswählen` oder `[H] Zurück zum Hauptmenü`.
Bei `[2]` erzeugt das Toolkit das Assessment einmal, listet nur Member mit Kandidat, blockiertem Element oder
bereinigungsrelevantem Ausschluss (`[n] Name | FQDN | Orphan: x | Empty: y`) und übergibt dasselbe Assessment an das
fokussierte Skript; freie FQDN-Eingaben gibt es nicht.

#### Orphan, Empty und Ausschlüsse

| Typ | Bedingung |
| --- | --- |
| `Orphan` | Die `policyId` des Snapshots fehlt im **vollständig** gelesenen Template-Inventar des Masters (alle Gruppen und auch nicht verwaltete Namen). Die direkte Abfrage `GET governancePolicyTemplates/{id}` muss unmittelbar vor der Rückfrage HTTP 404 liefern. |
| `Empty` | Das aktuelle verwaltete Template liefert Rollen- **und** Anwendungszuweisungen nachweislich, strukturell gültig und leer. Vor der Rückfrage wird es per exakter ID erneut gelesen. |

Ein sicherer Kandidat ist zusätzlich aktiv, besitzt `createdType = approvedByAdmin`, genau eine gültige Beziehungs-ID
(mindestens 8 Zeichen), gültige Governing- und Governed-Tenant-IDs (Master001 und der konfigurierte, eindeutig
aufgelöste Member), eine gültige Template-ID und einen lesbaren `policySnapshot` mit Version und beiden
Zuweisungssammlungen. Doppelte aktive Beziehungen derselben Template-ID, ein ausstehender, doppelter oder unbekannter
Request derselben Template-ID sowie `governedTenantCanTerminate = false` oder ein fehlerhafter Wert blockieren.
Liefert Graph `governedTenantCanTerminate` nicht, bleibt der Kandidat zulässig; Plan, Auswirkung und Diagnose weisen den
fehlenden Wert aus, und Microsoft Graph entscheidet beim PATCH über das tatsächliche Beendigungsrecht.

**Vollständiges Template-Inventar.** Das Assessment liefert additiv `TemplateInventoryAvailable`,
`TemplateInventoryComplete`, `TemplateInventoryIssue`, `TemplatesRead`, `TemplatesWithValidIdentity`,
`TemplatesWithInvalidIdentity`, `TemplateInventoryCapturedAt` und `TemplateInventoryIds`. Besitzt auch nur ein gelesenes
Template keine gültige ID, könnte es die gesuchte Policy sein: Jedes `Orphan` und `Empty` wird dann mit
`TemplateInventoryIncomplete` blockiert.

**Verfügbarkeit der Zuweisungen.** Nicht gelieferte, fehlerhafte oder teilweise gelieferte Zuweisungssammlungen sind nie
„null Zuweisungen“ (`Get-GovernanceEmptyTemplateEvidence`). Dieselbe Schutzregel gilt jetzt auch im historischen Pfad
`Get-TerminationCandidate`: Ein Template mit nicht gelieferten Rollen oder Anwendungen wird dort nicht mehr als `Empty`
angeboten.

**Ausschlüsse.** `OtherGroup` (bekanntes Template einer anderen Gruppe) bleibt immer `Excluded` mit
`Keine Änderung durch Option [6]`. Das Template `default` und `addOnTenant`-Beziehungen werden nie Kandidat. `Current`
und eine beendete Beziehung sind `NotApplicable`; `Missing` und `Stale` sind `Excluded` mit der Empfehlung
`Option [5] Update-GovernanceRelationship verwenden.`; noch nicht onboardete Member sind `Excluded` mit der Empfehlung
Option `[1]`; `terminationRequestedByGoverningTenant` ist `Excluded`, jeder unbekannte Status `Blocked`.

**Feste Rangfolge.** 1. Assessment- oder Inventarfehler, 2. ungültige oder nicht verfügbare Kandidatendaten,
3. nicht aktive Beziehung, 4. `default` oder `addOnTenant`, 5. Tenant- oder Konfigurationsabweichung, 6. `OtherGroup`,
7. doppelte aktive Beziehungen, 8. unsicherer Requestzustand, 9. `createdType`- oder Beendigungsrichtlinie,
10. `Orphan`, 11. `Empty`, 12. kein Kandidat. Eine Beziehung ist dadurch nie zugleich `OtherGroup` und `Orphan`,
`DataUnavailable` und `Empty`, doppelt und beendbar, `Current` und `Empty` oder beendet und aktiv.

#### Anmeldung, Rolle und Scopes im Member

Der Member wird mit der eigenen Zugriffskategorie `RelationshipManagement` angemeldet: Pflicht-Scope ist ausschließlich
`TenantGovernance-Relationship.ReadWrite.All` plus die PIM- und Benutzer-Scopes. Es gibt keine Einladungs-, Request- oder
Settings-Prüfung (`/directory/tenantGovernance/settings` wird nicht gelesen) und bei der Anmeldung keine
Rollenaktivierung. Die Rolle zum Beenden ist **Tenant Governance Relationship Administrator**, ersatzweise **Global
Administrator** mit WARNING; **Tenant Governance Administrator allein genügt nicht**. Ein Master-Konto per Delegation
(GDAP) wird am Claim `idp` oder an der HTTP-400-Ablehnung von `/me` erkannt und nur über `wids` geprüft; ein
Member-Konto mit Benutzerobjekt wird vor der ersten Rückfrage nur lesend in PIM geprüft. Aktiviert und neu angemeldet
wird erst nach der **ersten gültigen Einzelbestätigung**; lehnt der Operator alle Kandidaten ab, wird nichts aktiviert.
Nach einer PIM-Aktivierung mit Status `Provisioned` übernimmt genau eine weitere Anmeldung die Rolle ins Token (bei
verzögerter `wids`-Propagation höchstens drei Tokenversuche ohne zweite Aktivierung). Rollen-IDs stammen ausschließlich
aus den Abfragen der Master-Sitzung. Jeder Member wird mit seinem eigenen Konto angemeldet; ein Konto wird nie auf einen
anderen Tenant übertragen.

#### Revalidierung per exakter ID

Unmittelbar vor jeder Rückfrage (`KANDIDAT PRÜFEN`) liest der Master die Beziehung mit
`GET governanceRelationships/{id}` und vergleicht Beziehungs-ID, Status `active`, Governing- und Governed-Tenant,
Member-Zugehörigkeit, Template-ID, Version, `createdType` und `governedTenantCanTerminate` mit dem Plan. Eine einmal je
Member frisch gelesene Beziehungsliste weist neue Duplikate nach. Für `Orphan` muss die direkte Template-Abfrage
HTTP 404 liefern, für `Empty` muss das frisch gelesene Template weiterhin nachweislich leer sein. Jede fachliche Änderung
(bereits beendet, anderer Typ, andere Template-ID oder Version, neues Duplikat, Template wieder vorhanden oder gefüllt)
ergibt `SkippedStateChanged`; ein nicht nachweisbarer Zustand (Lesefehler, Berechtigung, Format) ergibt `Blocked`. Ein
alter Plan wird nie gepatcht: Unmittelbar vor dem PATCH folgt eine letzte Prüfung derselben ID.

#### Auswirkung und Einzelbestätigung

`AUSWIRKUNGEN` zeigt aus dem gespeicherten Snapshot jede Rollenzuweisung mit Rollen-ID, Gruppenname und Gruppen-ID, jede
Anwendung mit App-ID und Service-Principal-Objekt-ID, jede Berechtigung mit `resourceAppId`, Berechtigungs-ID und Typ,
die weiterhin über andere aktive Beziehungen gewährten und die entfallenden Rollen sowie einen Hinweis bei der letzten
aktiven Beziehung außer `default`. Für `Orphan` heißt das Template `Nicht mehr vorhandenes Template`; die exakte
Template-ID bleibt erhalten, ein gelöschter Name wird nie erfunden. Danach folgt `VERWAISTE BEZIEHUNG` beziehungsweise
`LEERE BEZIEHUNG`. Ein nicht lesbarer Snapshot blockiert den Kandidaten und wird nie als „keine Zuweisungen“ beschrieben.

`BEENDIGUNG BESTÄTIGEN` verlangt die ersten 8 Zeichen der angezeigten Beziehungs-ID (Groß-/Kleinschreibung egal,
Leerraum wird entfernt), etwa `c93dc7e9` für `c93dc7e9-3086-4468-8c25-64016d410377`. Eine falsche Eingabe wird
wiederholt; `[A] Kandidat ablehnen` lehnt genau diesen Kandidaten ab, `[S] Gesamten Bereinigungslauf anhalten` hält den
Lauf an, `[?] Hilfe` erklärt die Eingaben. Enter, `J`, die vollständige ID oder Sammelantworten beenden nichts; eine nicht
lesbare Eingabe hält den Lauf an. Gespeichert wird nur das bestätigte Präfix (`ConfirmationValue`).

#### Beenden und strenge Verifikation

`BEZIEHUNG BEENDEN` sendet im Member genau einen `PATCH /v1.0/directory/tenantGovernance/governanceRelationships/{id}` mit
`{ "status": "terminated" }` und einer neuen `client-request-id`; es gibt weder einen automatischen zweiten PATCH noch
einen Rückfall auf beta. HTTP 4xx ist `TerminationFailed`. Eine mehrdeutige Antwort (HTTP 5xx, keine Antwort, Abbruch)
wird nie wiederholt, sondern zuerst streng verifiziert. Ein geöffneter Schutzschalter bedeutet „nicht gesendet“.
Transport- und Sitzungsstörungen (HTTP 0, 401, Schutzschalter) beenden die weitere Verarbeitung dieses Members.

`BEENDIGUNG PRÜFEN` liest dieselbe ID im Master mit begrenztem Backoff bis `-TimeoutMinutes`. **Verifiziert ist nur
`status = terminated` derselben Beziehungs-ID mit demselben Governing- und Governed-Tenant und derselben Template-ID.**
HTTP 404, eine fehlende Beziehung, `terminationRequestedByGoverningTenant`, `unknownFutureValue` und jeder andere nicht
aktive Status sind keine verifizierte Beendigung. Ein angenommener, aber nicht verifizierter PATCH bleibt
`TerminationAcceptedUnverified`; eine mehrdeutige Antwort ohne eindeutige Verifikation bleibt `TerminationOutcomeUnknown`.
Der Schutz vor Selbstaussperrung bleibt aktiv: Beziehungen, die eine delegierte Sitzungsrolle tragen, kommen zuletzt,
und eine Beziehung, nach deren Beendigung keine verbleibende aktive Beziehung die Rolle mehr gewährt, wird mit
`TerminationWouldRemoveActiveDelegatedRole` blockiert.

#### WhatIf, `-Confirm:$false` und Automation

| Lage | Verhalten |
| --- | --- |
| Interaktive Sitzung | Plan, `[F]`/`[A]`, danach je Kandidat Revalidierung und getippte Bestätigung. |
| `-WhatIf` | Nur Master-Lesezugriffe und Plan; keine Member-Anmeldung, kein PATCH; Kandidaten erhalten `WhatIf`. |
| `-Confirm:$false` | Keine Rückfrage, keine Member-Anmeldung, kein PATCH; Kandidaten erhalten `ConfirmationRequired`. `-Confirm:$false` ist nie eine Freigabe. |
| Nicht interaktive Sitzung | Wie `-Confirm:$false`; es wird nichts abgefragt. |

Die Bestätigung verwendet bewusst kein `ShouldProcess`. Unbeaufsichtigte Läufe beenden ohne eigenen, ausdrücklich
freigegebenen Bestätigungsmechanismus nichts; Automation liest ausschließlich die strukturierten Objekte, nie den
Konsolentext.

#### Teilfortschritt und erneuter Lauf

Ein abgelehnter Kandidat (`SkippedByOperator`), eine geänderte Lage (`SkippedStateChanged`), ein fehlgeschlagener PATCH
(`TerminationFailed`) oder eine Verifikationszeitüberschreitung (`TerminationAcceptedUnverified`) betreffen nur diesen
Kandidaten. `[S]` erhält alle abgeschlossenen Ergebnisse, markiert die übrigen Kandidaten als `NotAttempted` mit
`StoppedByOperator` und meldet keinen weiteren Member an. Ein erneuter Lauf ist gefahrlos, weil Microsoft Graph
maßgeblich bleibt und kein lokaler Zustand entsteht: Eine verifiziert beendete Beziehung ist nicht mehr aktiv und kein
Kandidat, abgelehnte oder fehlgeschlagene aktive Kandidaten erscheinen erneut, geänderte Elemente werden neu bewertet,
und jede noch aktive Beziehung wird vor einer erneuten Rückfrage per exakter ID geprüft. `CleanupRunId`,
`CleanupItemId`, `RelationshipId`, `MemberTenantId` und `AssessmentCapturedAt` korrelieren die Läufe.

#### Ergebnisvertrag

Je ausgewähltem Member:

```text
CleanupRunId, AssessmentCapturedAt, InitiatingAccount, MemberName, MemberTenantFqdn,
MemberTenantId, Status, TemplateInventoryComplete, PlanConsistent, CandidatesFound,
CandidatesConfirmed, CandidatesDeclined, CandidatesTerminated, CandidatesVerified,
CandidatesFailed, CandidatesBlocked, CandidatesSkippedStateChanged,
CandidatesAcceptedUnverified, CandidatesOutcomeUnknown, CandidatesWhatIf,
CandidatesNotAttempted, CandidatesConfirmationRequired, ExcludedItems, BlockedItems,
NotApplicableItems, DataUnavailableItems, StartedAt, CompletedAt, Duration,
AuthenticationIdentity, Error, Diagnostics, Items
```

`Status` ist `Clean`, `Terminated`, `PartiallyTerminated`, `Declined`, `Blocked`, `Failed`, `WhatIf`,
`ConfirmationRequired` oder `Stopped`. `Terminated` und `PartiallyTerminated` beruhen ausschließlich auf verifizierten
Beendigungen; ein Member, dessen PATCH-Ergebnisse nur unverifiziert, unbekannt oder fehlgeschlagen sind, ist `Failed`
(ein direkter Aufruf endet dann mit Exitcode 1). Die historischen Felder `Member`, `Terminated` (nur verifizierte Beendigungen),
`Failed`, `Skipped`, `Declined`, `Message` und `LegacyStatus` bleiben additiv erhalten. Jedes Item enthält unter anderem
`CleanupItemId`, Member- und Tenant-Identität, `RelationshipId`, `CandidateType`, `PolicyTemplateId`,
`PolicyTemplateVersion`, `TemplateDisplayName`, `CreatedType`, `GovernedTenantCanTerminate`,
`InitialRelationshipStatus`, `InitialRelationshipSnapshot`, `Impact`, `EligibilityReason`, `EligibilityDiagnostics`,
`BlockReasonCode`, `ExcludeReasonCode`, `ConfirmationDecision`, `ConfirmationValue`, `ConfirmationAttempts`,
`ConfirmedAt`, `RevalidatedAt`, `RevalidationStatus`, `TerminationRequestStatus`, `PatchSubmittedAt`,
`PatchClientRequestId`, `PatchRequestId`, `VerificationStatus`, `VerificationAttempts`, `FinalRelationshipStatus`,
`FinalObservedAt`, `Relationship`, `Template` und `FinalRelationship`. Jeder Kandidat besitzt genau ein `Outcome`:
`TerminatedVerified`, `TerminationAcceptedUnverified`, `TerminationOutcomeUnknown`, `TerminationFailed`,
`SkippedByOperator`, `SkippedStateChanged`, `Blocked`, `WhatIf`, `NotAttempted` oder `ConfirmationRequired`. Tokens,
Autorisierungsheader und Antwortkörper werden nie übernommen.

`BEREINIGUNGSERGEBNIS` zählt Member (`Verarbeitete Member`, `Member bereinigt`, `Teilweise bereinigt`,
`Ohne Kandidaten`, `Abgelehnt`, `Blockiert`, `Fehlgeschlagen`) und Kandidaten (`Kandidaten gefunden`, `Orphan`, `Empty`,
`Bestätigt`, `Abgelehnt`, `Beendet`, `Verifiziert`, `Status geändert`, `Unverifiziert`, `Fehlgeschlagen`,
`Nicht versucht`, `Ausgeschlossen`) und zeigt die nicht leeren Abschnitte `BEENDETE BEZIEHUNGEN`,
`ABGELEHNTE KANDIDATEN`, `STATUS GEÄNDERT`, `BLOCKIERTE KANDIDATEN`, `UNVERIFIZIERTE BEENDIGUNGEN`,
`FEHLGESCHLAGENE KANDIDATEN` und `NICHT VERSUCHTE KANDIDATEN` mit Member, Typ, Beziehungs-ID, Template-ID, Ergebnis und
Grund. Der Abschlussblock des Toolkits nennt `Vorgang: Bereinigungskandidaten beenden`, `Member-Umfang`,
`Verarbeitete Member`, `Bereinigte Member`, `Teilweise bereinigt`, `Beendete Beziehungen`, `Abgelehnte Kandidaten`,
`Blockierte Elemente`, `Status geändert`, `Unverifizierte Beendigungen`, `Fehlgeschlagene Kandidaten` und
`Nicht versucht`; die Labels der historischen Request-Erstellung werden nicht verwendet.

#### Automic-Zerlegung, Leistung und Abgrenzung

Unabhängig aufrufbare Kernel sind das Assessment (`Get-GovernanceRelationshipCleanupAssessment`), der Plan
(`New-GovernanceRelationshipCleanupPlan`), die Revalidierung (`Test-GovernanceRelationshipCleanupCandidate`), die
Ausführung (`Invoke-GovernanceRelationshipCleanupTermination`) und die strenge Verifikation
(`Confirm-GovernanceRelationshipTermination`). Ein Lauf liest genau ein Assessment (ein Template-, ein Beziehungs- und
ein Request-Inventar), je Member mit Kandidaten eine gefilterte frische Beziehungsliste und je Kandidat nur exakte
ID-Lesezugriffe; Templates und Beziehungen werden nie je Kandidat vollständig neu gelesen. Member werden nacheinander
angemeldet. Wie Option `[5]` erzwingt Option `[6]` kein Member-Limit je Lauf (`Assert-MemberLimit` gilt nur für den
End-to-End-Lauf): Tokens bleiben ausschließlich im Arbeitsspeicher, und jede Mutation setzt geprüfte Restlaufzeiten
beider Sitzungen voraus.

`Find-GovernanceRelationshipCandidate.ps1` bleibt der rein lesende historische Einstieg (Direktaktion `-Action 8`).
Die historische Direktaktion `-Action 9` ruft `Remove-GovernanceRelationshipCandidate.ps1 -LegacyCandidateTermination`
auf und behält deren bisherigen Ablauf. Die bewusste Beendigung einer oder aller aktiven Beziehungen eines Members ist
nicht Teil von Option `[6]`, sondern der geplanten Option `[7]` vorbehalten.

### Fokussiertes Initial-Onboarding über Option [1]

Option `[1]` ist ausschließlich für Member ohne aktive Governance-Beziehung zuständig. Vor der Auswahl führt das
Toolkit in Master001 die schreibfreie
`Find-GovernanceTenantOnboardingCandidate.ps1`-Ermittlung aus. Dabei wird jeder konfigurierte FQDN in die kanonische
Tenant-ID aufgelöst; Beziehungen werden ausschließlich über `governedTenantId` zugeordnet. Ein gleichlautender
Anzeigename spielt für den Match keine Rolle.

Für jeden konfigurierten Member wird genau eines der folgenden Kandidatenfelder ausgegeben:

| Status | Bedeutung |
| --- | --- |
| `AlreadyOnboarded` | Mindestens eine aktive Governance-Beziehung existiert. Fehlende oder veraltete zusätzliche Templates sind Beziehungspflege, kein Onboarding. |
| `NotOnboarded` | Keine aktive Beziehung, keine gültige Initial-Einladung und kein passender offener Initial-Request. |
| `PendingOnboarding` | Keine aktive Beziehung, aber eine gültige Einladung oder ein passender offener Initial-Request erlaubt die Fortsetzung. |
| `ResolutionFailed` | FQDN/Tenant-ID, Konfiguration oder der Master-only-Discovery-Zustand konnten nicht zuverlässig ermittelt werden. |

Option `[1]` zeigt anschließend nur `NotOnboarded`- und `PendingOnboarding`-Kandidaten zur Auswahl an. Der Operator
wählt genau einen Kandidaten, alle Kandidaten oder nur ausstehendes Onboarding. Bereits onboardete Member werden als
erfolgreicher No-change-Zustand berichtet; sie lösen weder eine Member-Anmeldung noch Einladung, Request oder Annahme
aus. Sind alle Member bereits onboardet, endet die Operation erfolgreich ohne Onboarding-Aktion.

Der fokussierte Ablauf besteht ausschließlich aus:

```text
Member -> Master   gültige Einladung wiederverwenden oder initial erzeugen
Master -> Member   nur noch fehlende Initial-Requests der Tenant-Gruppe anlegen
Member             jeden vorhandenen oder neuen Initial-Request explizit bestätigen
Master             aktive Beziehung je erwarteter Template-ID und Version verifizieren
```

Direkte schreibfreie Kandidatenermittlung:

```powershell
$candidateParameters = @{
    GoverningTenantFqdn = '6hys28.onmicrosoft.com'
    ConfigurationPath   = '.\governanceRelationships\6hys28.onmicrosoft.com'
}
$candidate = .\governanceRelationships\Find-GovernanceTenantOnboardingCandidate.ps1 @candidateParameters
$candidate | Format-Table MemberName, MemberTenantFqdn, Status, ActiveRelationshipCount, PendingInitialRequestCount
```

Direktes Initial-Onboarding eines genau konfigurierten Members:

```powershell
$onboardingParameters = @{
    GoverningTenantFqdn       = '6hys28.onmicrosoft.com'
    ConfigurationPath         = '.\governanceRelationships\6hys28.onmicrosoft.com'
    GovernedTenantFqdn        = 'm365x61557987.onmicrosoft.com'
    RoleActivationDurationHours = 4
}
$result = .\governanceRelationships\Invoke-GovernanceTenantOnboarding.ps1 @onboardingParameters
$result | Format-List
```

Ohne `-GovernedTenantFqdn` verarbeitet der direkte fokussierte Aufruf alle konfigurierten Member. Das Menü selbst
ermittelt und präsentiert die Kandidatenliste; das fokussierte Skript verwendet bei direkter Ausführung kein `Read-Host`.

Das Onboarding-Ergebnis enthält:

```text
MemberName, MemberTenantFqdn, MemberTenantId, Status, Reason, InvitationId,
InvitationCreated, InvitationReused, TemplatesRequired, InitialRequestsFound,
InitialRequestsCreated, RequestsAccepted, RequestsSkipped, RequestsFailed,
RelationshipsExpected, RelationshipsVerified, AuthenticationIdentity,
StartedAt, CompletedAt, Duration, Error, Diagnostics
```

Ergebnisstatus:

| Status | Bedeutung |
| --- | --- |
| `Onboarded` | Alle erwarteten Initial-Beziehungen sind mit der erwarteten Template-ID und Version aktiv verifiziert. |
| `AlreadyOnboarded` | Vor der Operation bestand mindestens eine aktive Beziehung; es wurde keine Onboarding-Mutation durchgeführt. |
| `PendingOnboarding` | Requests wurden noch nicht bestätigt oder bleiben offen, ohne technischen Fehler. |
| `Skipped` | Die Onboarding-Aktion oder Einladung wurde durch den Operator beziehungsweise `-WhatIf` nicht ausgeführt. |
| `Failed` | Anmeldung, Autorisierung, Graph, Request-Erstellung/-Annahme, Tenant-Validierung oder Verifikation ist technisch fehlgeschlagen. |

Nach einer erfolgreichen PIM-Aktivierung wird die Aktivierungsanforderung nicht wiederholt. Fehlt nur die erwartete Rolle
im unmittelbar danach ausgestellten `wids`-Claim, zeigt das Toolkit höchstens drei Tokenversuche mit den eindeutigen
Auswahlen `[W] warten`, `[R] jetzt erneut anfordern` und `[A] aktuellen Vorgang abbrechen`. Tenant, Konto und Scopes
werden bei jedem Token erneut strikt geprüft. Abbruch oder eine nicht interaktive Sitzung liefert
`PendingOnboarding` mit `Reason = RolePropagationPending` und ohne technischen Fehler; nach ausgeschöpften drei
Tokenversuchen bleibt das bestehende `Failed` mit Rollen- und sicherer Token-Diagnose.

Option `[1]` verarbeitet absichtlich keine `Stale`-Aktualisierung, keinen Wartungs-PendingRequest-Backlog eines bereits
onboardeten Members, keine `OtherGroup`-, `Orphan`- oder `Empty`-Bereinigung und keine Terminierung. Diese Aufgaben
werden für `Stale` und passende `Missing`-Items über die sichtbare Option `[5]` bearbeitet; verwaiste oder leere
Beziehungen beendet ausschließlich die sichtbare Option `[6]`, und die bewusste Beendigung beliebiger Beziehungen eines
Members bleibt der geplanten Option `[7]` vorbehalten.

`Invoke-GovernanceRelationship.ps1` bleibt weiterhin direkt aufrufbar. Die historischen direkten Aktionen `[10]` und `[11]` behalten
in diesem Refactor vorübergehend ihre bisherige, uneingeschränkte End-to-End-Semantik und werden nicht still auf den
neuen Onboarding-Vertrag umgelenkt. Sie sind Übergangseinstiege; eine spätere Maintenance-/Update-Operation ist nicht
Teil dieser Änderung.

Die historischen direkten Beziehungsaktionen `[3]` und `[4]` fragen im dortigen interaktiven Betrieb den Statusfilter ab; `[1] Nur aktive
Beziehungen` ist die Vorgabe. `[2]` zeigt ausschließlich `terminated`, `[3]` alle zurückgegebenen Beziehungen.
Ausstehend (`pending`) gehört zu Governance Relationship Requests und ist kein Filterstatus der Governance
Relationships. `[4]` validiert den Member-FQDN gegen die geladene Konfiguration, löst dessen `governedTenantId` auf und
filtert Beziehungen serverseitig nach dieser Tenant-ID. Der Statusfilter wird nach der bestehenden vollständigen
Pagination lokal angewendet. Direkte Aufrufe verwenden dafür `-RelationshipStatus Active|Terminated|All` und geben die
vollständigen Graph-Objekte zurück; die interaktive Menüansicht unterdrückt deren zusätzliche Rohdarstellung.

Die historischen Bereinigungsaktionen sind bewusst getrennt: Direktaktion `[8] Find-GovernanceRelationshipCandidate` liest nur und findet
Kandidaten; Direktaktion `[9] Remove-GovernanceRelationshipCandidate` (intern mit `-LegacyCandidateTermination`) beendet
ausschließlich Beziehungen, die aus dem aktuellen
Abgleich als `Orphan` oder `Empty` klassifiziert wurden. Jeder Kandidat wird einzeln bestätigt und anschließend
verifiziert. Eine leere Kandidatenmenge ist ein erfolgreiches Ergebnis ohne Zustandsänderung; ein beliebiges aktives,
aktuelles, veraltetes (`Stale`) oder fremdgruppiges (`OtherGroup`) Beziehungsobjekt ist über diese Operation nicht
beendbar. Die sichtbare Option `[6]` verwendet dasselbe Skript ohne diesen Schalter mit den strengeren Regeln aus
[Fokussierte Bereinigung über Option [6]](#fokussierte-bereinigung-über-option-6).

Für Operationen, die einen oder alle Member unterstützen, nennt die Auswahl nun ausdrücklich:
`Mit [Enter] werden alle konfigurierten Member verarbeitet:`. Ein eingegebener FQDN wird weiterhin vor Beginn gegen
die Konfiguration geprüft; die bestehende sequenzielle Verarbeitung bleibt erhalten.

Die historischen direkten Aktionen `[5]`, `[6]` und `[7]` geben vor `AUSGABE ABGESCHLOSSEN` getrennte Gesamt- und Memberübersichten aus.
Die historische direkte Aktion `[5]` aggregiert Current, Missing, Stale, PendingRequest, Orphan, Empty und OtherGroup
sowie Handlungshinweise (historische Direktaktionen `-Action 6` und `-Action 7`; für Orphan und Empty die sichtbare
Option `[6]`). Die historische direkte Aktion `[6]` trennt bestehende
PendingRequests von neu angelegten oder fehlgeschlagenen Requests. Die historische direkte Aktion `[7]` trennt gefundene,
angenommene, übersprungene, fehlgeschlagene, verifizierte und weiterhin
ausstehende Requests. Die Zähler stammen ausschließlich aus den strukturierten Ergebnissen und dem im selben Lauf
verifizierten Graph-Zustand; keine der Optionen startet die nächste automatisch.

Fehler nach dem Start des Menüs werden zunächst kurz angezeigt und bieten danach `[D] Diagnosedetails anzeigen`,
`[R] Vorgang erneut versuchen` und `[H] Zurück zum Hauptmenü` an. Die Detailansicht zeigt den originalen ErrorRecord
kontextuell und bereinigt Tokens, Autorisierungsheader und andere Geheimnisse vor der Ausgabe; mit `[B]` kehrt sie zur
Fehlerauswahl zurück. Bei einem Fehler der initialen Master-Authentifizierung lautet die Beenden-Option
`[Q] Toolkit beenden`. Im Hauptmenü ist `[Q]` ausschließlich für das Beenden des gesamten Toolkits reserviert.

Alle fokussierten Skripte lassen sich auch direkt nicht-interaktiv über Parameter aufrufen und nutzen dieselben Module unter `GovernanceToolkit\` (`Diagnostics.ps1`, `Console.ps1`, `Engine.ps1`, `Authentication.ps1`, `Pim.ps1`, `Templates.ps1`, `Relationships.ps1`, `Termination.ps1`).

## Inhalt

- [Interaktives Governance Relationship Toolkit](#interaktives-governance-relationship-toolkit)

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
- **Rolle zum Beenden.** Beenden braucht in jedem Member die Rolle **Tenant Governance Relationship Administrator**, ersatzweise **Global Administrator**; **Tenant Governance Administrator genügt nicht** (Lennart: keine Alternative). Dazu der Scope `TenantGovernance-Relationship.ReadWrite.All` im Member: optional im Token, nur das Beenden braucht ihn. Beides braucht nur, wer Beziehungen beenden will; fehlt etwas, wird nichts gefragt und nichts beendet, und der Member bleibt Ready ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).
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

Lauf (vor jeder Annahme eines Requests fragt das Skript nach; erst nach Requests, Annahme und Prüfung fragt es am Ende je Orphan oder Empty nach einer getippten Bestätigung):

```powershell
$results = .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
$results | Format-Table Member, Status, Mode, RoleUsed, Created, Renewed, Current, Pending, Orphans, Empty, Terminated, TerminationFailed, TerminationSkipped, TerminationDeclined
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
  ● Phasen abgeschlossen: Abgleich, Requests, Annahme. Ergebnis: 1 Ready.
  Member   Status  Created Renewed Current Orphans Terminated TerminationSkipped Abgelehnt Dauer
  ──────── ─────── ─────── ─────── ─────── ─────── ────────── ────────────────── ───────── ────────
  <member> Ready         1       0       0       0          0                  0         0 00:00:54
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
| `-WhatIf`, `-Confirm` | nein | `-WhatIf`: nur Anmeldungen und lesende Aufrufe; die Fragen zum Beenden werden nur aufgelistet. `-Confirm:$false` unterdrückt die Rückfrage vor jeder Annahme. **Zum Beenden gibt es dann keine Rückfrage, und nichts wird beendet** (eine WARNING nennt die Kandidaten): Dort heißt `-Confirm:$false` nie „ja“. |

Es gibt keinen Parameter für Rolle, Login-Hint oder Gerätecode.

## Konfigurationsdatei

Pro Master eine Datei `governanceRelationships\<master>\governanceRelationships.json`. Sie liefert, was Microsoft Graph nicht liefern kann: **welche Member** es gibt und **zu welcher Tenant-Gruppe** jeder gehört. Atruvia pflegt sie.

```json
{
    "iamStage": "Entwicklung",
    "governanceTenantPrimaryDomain": "<master>.onmicrosoft.com",
    "governanceTenantId": "",
    "tenantGroupBank": [
        {
            "tenantPrimaryDomain": "<member-a>.onmicrosoft.com",
            "tenantId": "",
            "memberName": "<Member-Anzeigename>"
        }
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
| `memberName` | Optionaler konfigurierter Anzeigename. Fehlt er, zeigt Option `[4]` den FQDN genau einmal und erfindet keinen Namen. |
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
6. Mit `-ConfigurationPath`: Gruppe und Präfix je Member bestimmen und die verwalteten Templates aus Graph lesen. Die Konsole zeigt je Member eine Zeile mit Gruppe, Präfix und Zählung und je Template eine Zeile (Name, Version, Zuweisungen); die Logdatei bekommt die ausführliche Tabelle. Ein Member ohne eindeutige Gruppe ist Failed und wird nie angemeldet. Ein Member ohne verwaltete Templates, aber mit aktiven Beziehungen, wird im Modus reconciliation angemeldet, damit Orphan/Empty ermittelt und in der abschließenden Phase BEENDEN bestätigt werden können.

**Je Member** (nacheinander, Fehler stoppen den Stapel nicht)

1. Am Member anmelden, prüfen, Rolle wählen und bei Bedarf aktivieren oder (mit `-RenewExpiringRole`) erneuern. Bei einem Master-Konto (Delegation) wird die Rolle stattdessen aus dem Token übernommen, ohne PIM.
3. Onboarding: eine gültige Einladung wiederverwenden, sonst senden. Der Master bestätigt sie in Graph (Backoff bei Propagation).
4. **Abgleich** je verwaltetem Template:

| Klasse | Bedingung | Aktion |
| --- | --- | --- |
| Missing | keine aktive Beziehung mit dieser `policyId` | Request anlegen |
| Stale | Beziehung vorhanden, Version ungleich Version des Templates (als Zahlen) | neuen Request anlegen |
| Current | gleiche Version | nichts |
| PendingRequest | für das Template liegt schon ein offener Request vor | keinen weiteren anlegen; im End-to-End-Lauf über dieselbe bestätigte Annahme und Verifikation führen, sonst offen lassen |

Beim Abgleich gemeldet, ohne Frage. Nur die in der späteren Phase BEENDEN nach erneutem Lesen weiterhin passenden Fälle werden gefragt:

| Klasse | Bedingung | Ausgabe |
| --- | --- | --- |
| Orphan | aktive Beziehung (`createdType = approvedByAdmin`), deren `policyId` zu keinem Template des Masters passt | WARNING in Konsole und Log, kann später in BEENDEN angeboten werden |
| Empty | aktive Beziehung (`createdType = approvedByAdmin`) zu einem verwalteten Template ohne Rollenzuweisungen und Anwendungen | WARNING in Konsole und Log; nie ein Request zur Erneuerung, auch bei anderer Version; kann später in BEENDEN angeboten werden (Grund `leeres Template <Name>`) |

Nur gemeldet, nie bearbeitet:

| Klasse | Bedingung | Ausgabe |
| --- | --- | --- |
| OtherGroup | Beziehung zu einem Template einer anderen Gruppe oder mit nicht verwaltetem Namen | Hinweis ohne Warnung |

Die Beziehung zum Template `default` und Beziehungen mit `createdType = addOnTenant` zählen nie. Ein leeres Template ohne Beziehung bekommt weder einen Request noch eine Frage.

5. **Requests anlegen (Master).** Ein `POST governanceRequests` je Missing oder Stale Template, nacheinander. Der Schlüssel für das Template ist in v1.0 `tenantGovernancePolicyTemplate@odata.bind`. **Live lehnte v1.0 ihn ab** (`Invalid bind property name`); der einmalige Rückfall auf beta mit `governancePolicyTemplate@odata.bind` funktionierte. Die Logdatei nennt den Rückfall als WARN, mit der Antwort von v1.0; die Konsole zeigt einmal je Lauf die kurze Zeile `Request über beta angelegt` (die Einzelheiten dort nur mit `-Diagnostic`). Lehnt Graph ab, weil für das Template schon eine aktive Beziehung besteht, zählt das Template als Current.
6. **Annehmen (Member).** Das Skript wartet, bis neue und bereits bestehende relevante PendingRequests im Member sichtbar sind, ordnet sie über Request-ID und `policyId` zu, zeigt den Snapshot in einem Rahmen und sendet `PATCH status = accepted`. Die eindeutige Tastenfolge lautet `[J] Ja`, `[A] Ja, alle`, `[N] Nein`, `[K] Nein, keine`, `[S] Anhalten`, `[?] Hilfe`. A und K gelten nur für den aktuellen Request-Stapel; S stoppt die weitere Verarbeitung. Die historische Direktaktion `-Action 6` legt bestehende Requests nie neu an; die historische Direktaktion `-Action 7` und der End-to-End-Ablauf können sie annehmen.
7. **Prüfen (Master).** Das Skript liest die Beziehungen mit Backoff, bis zu jedem angenommenen Request eine aktive Beziehung mit erwarteter `policyId` und Version besteht. Erst dann zählt sie als Created (war Missing) oder Renewed (war Stale).
8. **Beenden (Member), zuletzt.** Nur nach expliziter Eingabe der ersten 8 Zeichen der Beziehungs-ID: je bestätigter Beziehung `PATCH status = terminated`, danach prüft der Master mit Backoff, dass sie nicht mehr aktiv ist ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).

Der Member ist **Ready**, wenn alles bestätigt ist; bei nur noch gültig offenen Requests ist er **Pending** und nicht Failed. Technische Lese-, PATCH- oder Verifikationsfehler bleiben **Failed**. Vor dem ersten Schreibzugriff müssen beide Tokens noch mindestens 5 Minuten gelten.

Das Skript sendet nur GET sowie POST (Einladung, PIM-Aktivierung, PIM-Deaktivierung nur bei der Erneuerung einer Rolle mit `-RenewExpiringRole`, Request) und PATCH (Annahme eines Requests; Beenden einer Beziehung nur nach einem ausdrücklichen Ja).

## Anmeldungen und Rollen

Das Skript gibt beim ersten Besuch eines neuen Member-Tenants kein Konto vor. Authentifizierungszustände werden intern
als `Master::<TenantId>` bzw. `Member::<TenantId>` getrennt gehalten. Beim Wechsel von Member002 zu Member001 wird daher
weder Konto-Hint noch Rolle oder PIM-Zeitfenster des ersten Members übernommen; die AzureApiEngine hält Tokens getrennt nach
Tenant+Scope. Im Browser darf ein lokales Member-Konto oder ein autorisiertes Master/GDAP-Konto gewählt werden. Nur beim
erneuten Besuch desselben Tenant oder bei dessen PIM-Zweitanmeldung darf das bereits geprüfte Konto als Hinweis verwendet
werden; eine abweichende Auswahl wird abgelehnt. Das Fenster kann hinter anderen Fenstern liegen. Der `tid`-Claim und die
effektive Tenant-ID der Engine müssen vor dem ersten Graph-Aufruf exakt zur Ziel-Tenant-ID passen.

**Rollenwahl, je Tenant in fester Reihenfolge** (Master und Member gleich):

1. Tenant Governance Administrator, bereits aktiv: wird verwendet.
2. Tenant Governance Administrator, eligible: wird aktiviert.
3. Global Administrator, bereits aktiv: wird verwendet, mit WARNING.
4. Global Administrator, eligible: wird aktiviert, mit WARNING.
5. Keine davon: Abbruch mit Konto, Tenant und beiden Rollennamen.

Global Administrator ist nur der Rückfall. Dass er die Schreibaufrufe (Einladung, Annahme) ohne Tenant-Governance-Rolle ausführen darf, ist nicht live belegt.

**Rolle zum Beenden** (nur im Member, wenn Kandidaten vorhanden sind; geprüft wird sie vor der ersten Frage, aktiviert, erneuert oder per Anmeldung ins Token übernommen erst nach der ersten richtig getippten Bestätigung). Beenden braucht in jedem Member die Rolle Tenant Governance Relationship Administrator, ersatzweise Global Administrator; Tenant Governance Administrator genügt nicht; Lennart: keine Alternative. Dieselbe feste Reihenfolge:

1. Tenant Governance Relationship Administrator, bereits aktiv: wird verwendet.
2. Tenant Governance Relationship Administrator, eligible: wird aktiviert.
3. Global Administrator, bereits aktiv: wird verwendet, mit WARNING.
4. Global Administrator, eligible: wird aktiviert, mit WARNING.
5. Keine davon: Es wird nichts gefragt und nichts beendet (eine Meldung mit Konto, Tenant und beiden Rollen; die Kandidaten zählen als `TerminationSkipped`); alles andere läuft weiter.

Die Rolle des Members wird vor Phase 2 vorbereitet, weil Requests und Annahme sie brauchen. Die Rolle zum Beenden wird erst nach der ersten richtig getippten Bestätigung in BEENDEN aktiviert; danach folgt **genau eine** weitere Anmeldung, deren Token beide Rollen trägt. Sind beide Rollen nur berechtigt und bestätigt der Operator ein Beenden, gibt es deshalb zwei frische Anmeldungen im Member (eine vor Phase 2, eine in BEENDEN). Lehnt er alle Kandidaten ab, wird die Rolle zum Beenden nicht aktiviert, und es gibt keine weitere Anmeldung. Dient Global Administrator für beide Zwecke, wird er nur einmal aktiviert. Läuft eine aktive Rolle zum Beenden in weniger als 15 Minuten ab, gelten die Regeln der Erneuerung (unten): Nur eine PIM-Aktivierung, frühestens 5 Minuten nach ihrem Beginn und nur mit `-RenewExpiringRole` wird sie erneuert, ebenfalls erst nach der ersten Bestätigung. Ohne den Schalter wird nichts gefragt und nichts beendet (eine Meldung, die Kandidaten zählen als `TerminationSkipped`); die Meldung nennt, die Rolle im Entra Admin Center zu deaktivieren und das Skript erneut zu starten oder es mit `-RenewExpiringRole` zu starten. Bei einem Master-Konto (Delegation) steht die Rolle zum Beenden im Token; es gibt keine PIM-Abfrage und keine Aktivierung ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).

**Aktivierungsdauer.** Das Skript liest die PIM-Richtlinie einer Rolle nie und hat keine feste Dauer. Ohne `-RoleActivationDurationMinutes` sendet `selfActivate` keine eigene Dauer (kein `scheduleInfo`): Der Tenant legt sie fest, und das Skript rechnet die Restlaufzeit aus dem Ende der entstehenden aktiven Zuweisung (`endDateTime`), wie bei jeder aktiven Rolle. Mit `-RoleActivationDurationMinutes` sendet es genau diese Dauer (`scheduleInfo` mit `expiration` `AfterDuration`). Dass der Tenant einen Request ohne `scheduleInfo` annimmt, ist **nur live zu klären** (siehe [Nicht getestet](#getestet-und-nicht-getestet)).

| Lage | Gesendet | Log und Ergebnis |
| --- | --- | --- |
| keine Angabe, Tenant nimmt an | kein `scheduleInfo` | `Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest ...`, danach `... aktiviert (Status ..., gültig bis ..., vom Tenant festgelegte Dauer: N Minuten)` |
| Angabe, Tenant nimmt an | `scheduleInfo` mit der Dauer | `Aktivierungsdauer: N Minuten (Vorgabe des Operators)` |
| keine Angabe, Tenant verlangt eine Dauer (HTTP 400 wegen der Dauer) | nur dieser eine Request | Stopp: `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben`, mit der Antwort des Tenants. Kein zweiter Versuch, kein geratener Wert. |
| Angabe, Tenant lehnt sie ab (`ExpirationRule`) | nur dieser eine Request | Der Tenant ist Failed; die Meldung nennt die Antwort des Tenants. Kein zweiter Versuch, keine gekürzte Dauer. |

Eine Vorgabe von höchstens 15 Minuten stoppt den Tenant, bevor etwas aktiviert oder deaktiviert wird: Nach der Aktivierung kommt die zweite Anmeldung, und danach müssen noch mindestens 15 Minuten bleiben, die Prüfung der Restlaufzeit bestünde also nie. Bleibt nach der Aktivierung ohne Vorgabe weniger als 15 Minuten (der Tenant hat eine kurze Dauer festgelegt), stoppt der Tenant mit `Restlaufzeit ... nur N Minuten`.

**Rolle läuft bald ab (Erneuerung).** Das Log nennt die begrenzende Restlaufzeit einer aktiven Rolle (`bereits aktiv, Restlaufzeit N Minuten`). Die Konsole trennt dagegen den Rollenstatus, das tatsächliche PIM-Aktivierungsfenster (`Rollenaktivierung: HH:mm–HH:mm Uhr`) und die eigenständige Tokenlaufzeit (`Aktuelles Token gültig für weitere N Minuten.`). Die begrenzende Restlaufzeit ergibt sich aus dem früheren Ende von Rolle und Token; eine Zuweisung ohne Ende macht die Rolle unbefristet (`Restlaufzeit unbefristet`). Bleiben weniger als 15 Minuten, kann das Skript die Rolle vor dem ersten Governance-Aufruf erneuern, für Master und Member gleich, **aber nur mit `-RenewExpiringRole`**:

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
| Member-Rolle und Beendigungsrolle sind beide nur berechtigt, ein Beenden wird bestätigt: drei Anmeldungen (initial, nach Aktivierung der Member-Rolle, nach der Aktivierung der Beendigungsrolle im Anschluss an die erste Bestätigung) | 3 |
| Member-Rolle ist schon aktiv, Beendigungsrolle nur berechtigt, ein Beenden wird bestätigt: eine zweite Anmeldung nach der Aktivierung | 2 |
| Beendigungsrolle nur berechtigt, der Operator lehnt alle Kandidaten ab: keine Aktivierung, keine weitere Anmeldung | wie ohne Beenden |
| Ein bestätigtes Beenden mit einem Master-Konto (Delegation): die Rolle zum Beenden steht im Token | 1 |

Ein Token enthält nur Rollen, die bei seiner Ausstellung aktiv waren (Claim `wids`). Nach einer Aktivierung durch das Skript fehlt die Rolle im gehaltenen Token. Das Skript meldet dann erneut an und prüft, dass `wids` die Rolle enthält. Die Beendigungsrolle wird erst in der letzten Member-Phase aktiviert, nach der ersten richtig getippten Bestätigung; danach folgt genau eine weitere Anmeldung, deren Token beide Rollen trägt. Wenn sowohl die Member-Rolle als auch die Beendigungsrolle nur berechtigt sind, gibt es also zwei frische Anmeldungen. Nach einer Erneuerung stammt das gehaltene Token aus der alten Aktivierung; die neue Anmeldung liefert ein Token für die neue Laufzeit. Beispiel: Ein Master und ein Member, beide nur berechtigt: 4 Anmeldungen. Wer die Rolle vorher im Entra Admin Center aktiviert, braucht je Tenant eine.

**Laufzeit.** Tokens halten 60 bis 90 Minuten und werden nicht erneuert. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben; maßgeblich ist das frühere Ende von Token und aktiver Rolle. Eine aktivierte Rolle wird am Ende nicht deaktiviert; deaktiviert wird nur bei der Erneuerung mit `-RenewExpiringRole`. Höchstens 20 Member je Lauf; mehr stoppt vor jeder Anmeldung.

## Anmeldung mit einem Master-Konto (GDAP)

Am Member kann sich ein Operator mit einem **Konto des Masters** anmelden (Delegation, GDAP). Ein solches Konto hat im Member **kein Benutzerobjekt**: Es ist weder Mitglied noch Gast des Member-Tenants. Seine Rolle kommt über eine **Gruppe des Masters**, der das Template der Beziehung die Rolle im Member gewährt (`delegatedAdministrationRoleAssignments` im Snapshot der Beziehung). Graph beantwortet `/me` und die PIM-Abfragen für ein solches Konto mit HTTP 400 (`Current authenticated context is not valid for this request ... /me requires a signed-in user`). PIM gibt es für das Konto nicht, und es gibt nichts zu aktivieren.

**Voraussetzungen**

1. **Gruppenmitgliedschaft im Master.** Das Konto ist Mitglied der Master-Gruppe, die im Template die Rolle für den Member erhält (etwa `GDAP-Bnk-PIE-GlobalAdministrator`). Die Mitgliedschaft wird über ZIAM vergeben.
2. **Die Rolle steht im Template.** Das Template der Beziehung gewährt dieser Gruppe `Tenant Governance Administrator` oder `Global Administrator` (`roleTemplates` in `delegatedAdministrationRoleAssignments`). Eine andere Rolle erkennt das Skript für Requests und Annahme nicht. Zum Beenden gilt `Tenant Governance Relationship Administrator`, ersatzweise `Global Administrator` ([Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen)).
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

Dieser Abschnitt beschreibt die Phase BEENDEN des End-to-End-Laufs und der historischen Direktaktion `-Action 9`. Die sichtbare Option `[6]` verwendet strengere Regeln (vollständig nachgewiesenes Template-Inventar, Revalidierung per exakter ID, Verifikation ausschließlich über `status = terminated`); siehe [Fokussierte Bereinigung über Option [6]](#fokussierte-bereinigung-über-option-6).

Ein Lauf macht alles: **suchen, Requests anlegen, annehmen, prüfen, zuletzt nachfragen und beenden.** Das Skript beendet nie ohne eine passende getippte Bestätigung des Operators. Die Funktion setzt `-ConfigurationPath` voraus, weil nur dann die Templates des Masters bekannt sind. Das Beenden löscht, was bei der Erstellung der Beziehung bereitgestellt wurde, und ist nicht umkehrbar.

**Voraussetzung.** Beenden braucht in jedem Member die Rolle **Tenant Governance Relationship Administrator**, ersatzweise **Global Administrator**; **Tenant Governance Administrator genügt nicht**; Lennart: keine Alternative. Dazu der Scope `TenantGovernance-Relationship.ReadWrite.All` im Member:

- **Optional im Token.** Fehlt er, schlägt die Anmeldung nicht fehl, und Abgleich, Requests, Annahme und Prüfung laufen wie sonst.
- **Nur das Beenden braucht ihn.** Liegen Kandidaten vor und fehlt er, gibt es vor jeder Frage genau eine WARNING mit Tenant, Konto, Scope und Kandidatenliste. Es wird nichts gefragt und nichts beendet; das Skript fordert die Einwilligung nicht an.
- **Die vollständige Scope-Liste gemeinsam einwilligen.** Das Skript meldet sich mit `https://graph.microsoft.com/.default` an; das Token trägt genau die Scopes, für die im Tenant eine Einwilligung besteht. Die Einwilligung für den Member muss deshalb die ganze Liste in einem Schritt enthalten: `TenantGovernance-Invitation.ReadWrite.All`, `TenantGovernance-Request.ReadWrite.All`, `TenantGovernance-Relationship.ReadWrite.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` (siehe [Berechtigungen und API-Versionen](#berechtigungen-und-api-versionen)).

**Was angeboten wird.** Nur aktive Beziehungen mit `createdType = approvedByAdmin`:

| Klasse | Bedingung |
| --- | --- |
| Orphan | Die `policyId` passt zu **keinem** Template des Masters (in keiner Gruppe). |
| Empty | Das verwaltete Template der Beziehung hat weder Rollenzuweisungen noch Anwendungen; beide Sammlungen müssen nachweislich geliefert und gültig sein. Nicht gelieferte oder fehlerhafte Zuweisungsdaten zählen nie als leer. |

Nie angeboten werden OtherGroup (Template einer anderen Gruppe), das Template `default`, `addOnTenant`, Beziehungen anderer `createdType` oder Status und Beziehungen ohne lesbare `policyId`. Die Prüfung läuft auch, wenn die Gruppe keine verwalteten Templates hat. Hat der Master keine Template-Liste geliefert (Lesefehler, oder kein einziges Template, auch nicht `default`), wird **nichts** angeboten: Eine leere Liste nach einem Fehler darf nie jede Beziehung zu einer verwaisten machen. Bei einem Lesefehler endet der Lauf ohnehin vor dem ersten Member.

**Ablauf: erst entdecken, am Ende ausdrücklich fragen.** Beim Abgleich meldet das Skript Orphan und Empty samt Snapshot-Informationen, stellt aber **keine Frage** und sammelt keine Antworten. Pro Member folgen Anmeldung und Rolle, Abgleich, Requests, Annahme und Prüfung. Erst danach beginnt im selben Member-Fenster die Phase **BEENDEN**.

Vor der ersten Frage liest das Skript die aktiven Beziehungen im Master erneut und klassifiziert sie frisch. Angeboten werden nur Beziehungen, die dann noch Orphan oder Empty sind. Eine Beziehung, die dieser Lauf erneuert oder angelegt hat, wird ausgeschlossen. Bei einer fehlenden Voraussetzung wird **vor jeder Frage** eine einzelne WARNING mit Tenant, Konto, fehlender Voraussetzung und der Liste der Kandidaten ausgegeben; nichts wird beendet und `TerminationSkipped` zählt die Kandidaten. Das Member bleibt deswegen Ready.

**Leere Beziehungen (Empty).** Für eine Beziehung, deren verwaltetes Template existiert, aber weder Rollenzuweisungen noch Anwendungen hat, legt das Skript **nie** einen Request zur Erneuerung an, auch wenn ihre Version veraltet ist. Sie wird in BEENDEN mit dem Grund `leeres Template <Name>` angeboten, mit derselben getippten Bestätigung und denselben Zeilen zu Abdeckung und Selbstaussperrung wie ein Orphan. Ein leeres Template **ohne** Beziehung bekommt weder einen Request noch eine Frage.

**Rückfrage** (einzeln je Beziehung, erst in der Phase **BEENDEN**; Vorgabe **Nein**). Konsole, offline mit Beispielwerten erzeugt:

```text
      ┌─ Beenden 1 von 2 ───────────────────────────────────
      │ Beziehung 2b65f85f-1111-2222-3333-444455556666
      │ Tenant    member.onmicrosoft.com (00000000-0000-0000-0000-0000000000b2)
      │ Grund     kein zugehöriges Template (fehlende Template-ID: b8ea4146-aaaa-bbbb-cccc-ddddeeeeffff)
      │ Snapshot  policyId b8ea4146-aaaa-bbbb-cccc-ddddeeeeffff · Version 2 · erstellt 2025-11-20 09:15 UTC (10:15 Ortszeit)
      │ Rollen    Global Administrator
      │ Anwendung keine
      │ Folge     Beenden entfernt, was diese Beziehung im Member-Tenant bereitgestellt hat (Global Administrator). Das ist nicht umkehrbar.
      │ Abdeckung Diese Rollen entfallen vollständig.
      │ Warnung   Dies ist die letzte aktive Beziehung außer 'default'; danach besteht im Member keine aktive Beziehung mehr außer 'default'.
      └─────────────────────────────────────────────────────
      ? member.onmicrosoft.com: Beenden 1 von 2: Zum Beenden der Beziehung 2b65f85f-1111-2222-3333-444455556666 die ersten 8 Zeichen der Beziehungs-ID eingeben ('2b65f85f'); jede andere Eingabe oder Leerzeile bedeutet Nein (Vorgabe: Nein):
```

- **Grund.** Orphan: `kein zugehöriges Template (fehlende Template-ID: <policyId>)`. Empty: `leeres Template <Name>`.
- **Erstellt.** `creationDateTime` der Beziehung in UTC und Ortszeit. Nur wenn das Feld wirklich fehlt, steht `erstellt: nicht verfügbar`.
- **Abdeckung.** Gewährt eine andere aktive Beziehung (Snapshot) eine der Rollen ebenfalls, steht `Eine weitere aktive Beziehung gewährt ebenfalls: <Rollen>`, sonst `Diese Rollen entfallen vollständig.`
- **Warnung.** Nur wenn im Member danach **keine aktive Beziehung außer `default`** bliebe.
- **Hinweis.** Nur wenn die Beziehung eine Rolle der aktuellen Delegationssitzung trägt: `Hinweis  Diese Beziehung trägt die Rolle der aktuellen Sitzung (<Rolle>, Delegation) und wird zuletzt beendet.` Das Wort `Hinweis` steht einmal, als Bezeichnung der Zeile.
- **Zähler.** `Beenden n von m` steht einmal je Zeile: im Titel des Rahmens und in der Eingabezeile.

Die Logdatei enthält dieselben Angaben als Klartextzeilen ohne Rahmen (`Beenden 1 von 2: Beziehung (ID: ...) mit dem Tenant ... — Grund: ...`, `Snapshot der Beziehung: ..., erstellt am ... UTC (... Ortszeit), ...`).

Die Bestätigung ist getippt: Nur die **ersten 8 Zeichen der Beziehungs-ID** gelten als Ja. Alles andere, einschließlich leerer Eingabe, ist Nein. Jede Beziehung wird einzeln und nacheinander gefragt; es gibt kein „Ja zu allen“.

| Lage | Verhalten |
| --- | --- |
| Gewöhnlicher Lauf in einer interaktiven Sitzung | Rückfrage je Beziehung. |
| `-WhatIf` | Die Fragen werden als Liste angezeigt; es wird nichts gefragt, gesendet oder beendet. |
| `-Confirm:$false` oder nicht interaktive Sitzung | Keine Rückfrage, **nichts wird beendet**, eine WARNING nennt die Kandidaten. `-Confirm:$false` heißt hier nie „ja“. |
| Falsche oder leere Eingabe | Nein; die Beziehung bleibt unverändert. |

**Ausführung** (im selben Member-Fenster, eine Beziehung nach der anderen: direkt nach der jeweiligen Bestätigung; Beziehungen, die eine Rolle der aktuellen Delegationssitzung tragen, erst nach der letzten Frage):

1. Voraussetzung: `TenantGovernance-Relationship.ReadWrite.All` im Member-Token, die Rolle zum Beenden und mindestens 5 Minuten Restlaufzeit in beiden Sitzungen. Bei Delegation muss `wids` Tenant Governance Relationship Administrator oder Global Administrator enthalten; bei einem Member-Konto muss PIM eine der beiden Rollen aktiv oder berechtigt zeigen. Fehlt etwas, wird nichts gefragt. Der Member bleibt Ready, es erscheint eine WARNING, und die Kandidaten zählen als `TerminationSkipped`. Muss die Rolle eines Member-Kontos erst aktiviert werden, geschieht das nach der ersten richtig getippten Bestätigung (siehe [Rolle zum Beenden](#beenden-verwaister-und-leerer-beziehungen)).
2. Erneute Prüfung nach dem Ja: Vor dem PATCH liest der Master die Templates der Tenant-Gruppe und die Beziehungen des Members **erneut** und ordnet die Beziehung neu ein. Ist sie nicht mehr derselbe Fall (etwa hat ein leeres Template inzwischen Rollen, das Template einer verwaisten Beziehung ist wieder da oder die `policyId` hat sich geändert), wird sie **nicht** beendet und zählt als `TerminationSkipped`; der Member bleibt Ready. Liefert das erneute Lesen einen Fehler oder kein einziges Template, wird ebenfalls nichts beendet. Nach einem Nein wird nichts erneut gelesen.
3. `PATCH /directory/tenantGovernance/governanceRelationships/{id}` (v1.0) mit `{ "status": "terminated" }` über `Invoke-Graph`, im Member. **Kein Rückfall auf beta.** Lehnt Graph ab, stehen HTTP-Status, `error.code` und `error.message` im Log; die Beendigung schlägt fehl und weitere Kandidaten werden versucht (außer nach einem Fehler ohne HTTP-Antwort, etwa einem offenen Schutzschalter).
4. Der Master liest die Beziehungen mit Backoff (Zeitlimit `-TimeoutMinutes`), bis die Beziehung nicht mehr `active` ist. Diese historische Prüfung gilt nur für den End-to-End-Lauf und `-Action 9`; die sichtbare Option `[6]` wertet ausschließlich `status = terminated` derselben Beziehungs-ID als verifiziert.
5. Schutz vor Selbstaussperrung: Vor jedem PATCH wird geprüft, ob verbleibende aktive Beziehungen (einschließlich der in diesem Lauf erneuerten) jede Delegationsrolle der Sitzung weiter gewähren. Träger der Sitzungsrolle werden zuletzt beendet; würde eine Rolle vollständig entfallen, wird die Beziehung übersprungen.

Das Log nennt jede Entscheidung und jeden Aufruf mit Beziehungs-ID, `policyId` und Template (bei Orphan `(keines)`), nie Tokens. Auch wenn für alle bestätigten Beziehungen zugleich nichts beendet wird (Voraussetzung fehlt, Phase 2 mit Problemen, Master nicht lesbar), steht je Beziehung eine WARNING mit diesen Angaben im Log; der Grund steht in der Meldung davor.

**Rolle zum Beenden.** Liegen nach dem erneuten Lesen Kandidaten vor, prüft das Skript vor der ersten Frage, ob die Rolle bereitsteht oder bereitgestellt werden kann (Delegation: allein `wids`; Member-Konto: PIM nur lesend). **Aktiviert, erneuert oder neu angemeldet wird erst nach der ersten richtig getippten Bestätigung.** Lehnt der Operator alle Kandidaten ab, aktiviert das Skript nichts.

- **Hauptweg: Master-Konto per Delegation (GDAP).** Das Konto ist Mitglied der Master-Gruppe, der das Template der Beziehung die Rolle im Member gewährt; die Mitgliedschaft in dieser Gruppe wird über ZIAM vergeben. Das Konto trägt die Rolle deshalb im Claim `wids`. Der bestehende Weg ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)) bleibt unverändert; zusätzlich liest das Skript aus `wids`:
  1. **Tenant Governance Relationship Administrator** enthalten: Diese Rolle gilt, **ohne** WARNING, auch wenn `wids` zusätzlich Global Administrator enthält.
  2. Sonst **Global Administrator** enthalten: Diese Rolle gilt, mit WARNING (einmal je Rolle und Tenant; war Global Administrator schon die Rolle des Members, erscheint keine zweite WARNING).
  3. Sonst wird nichts beendet; eine Meldung nennt Konto, Tenant und beide Rollen (das Log nennt die Rollen-IDs im Token).

  Es gibt keine PIM-Abfrage, keine Aktivierung und keine zweite Anmeldung. Die Rollen-IDs stammen per Anzeigename aus den Abfragen der Master-Sitzung (Snapshots, Templates, PIM-Zuweisungen); fest hinterlegte IDs gibt es nicht. **Kennt die Master-Sitzung die ID von Tenant Governance Relationship Administrator nicht** (kein Template, kein Snapshot und keine PIM-Zuweisung des Master-Kontos nennt die Rolle), lässt sich die Rolle im Token nicht erkennen: Eine eigene WARNING sagt das, und das Skript greift auf Global Administrator zurück, falls `wids` ihn enthält. **Damit der Hauptweg ohne Rückfall gelingt, muss das Template der Beziehung die Rolle `Tenant Governance Relationship Administrator` (`roleTemplates`) der Master-Gruppe gewähren, in der das Konto Mitglied ist.**
- **Member-Konto mit Benutzerobjekt (PIM).** Reihenfolge: Tenant Governance Relationship Administrator aktiv; berechtigt, dann aktivieren; Global Administrator aktiv; berechtigt, dann aktivieren, beide mit WARNING (einmal je Rolle und Tenant). Hat das Konto keine davon, entfallen alle Beendigungen mit **einer** Meldung, und die Kandidaten zählen als `TerminationSkipped`. Vor den Fragen liest das Skript nur PIM. Nach der ersten richtig getippten Bestätigung aktiviert es die Rolle (oder erneuert sie, siehe unten) und meldet sich **genau einmal** neu an; das neue Token trägt die Rolle des Members und die Rolle zum Beenden. Die Rolle des Members ist zu diesem Zeitpunkt schon aktiv, weil Requests und Annahme sie vorher brauchen. Waren beide Rollen nur berechtigt, meldet sich der Member deshalb insgesamt zweimal neu an: einmal vor Phase 2 für die Rolle des Members, einmal in BEENDEN für die Rolle zum Beenden. Dauer und Erneuerung folgen denselben Regeln wie bei der Rolle des Members: ohne eigene Dauer oder mit `-RoleActivationDurationMinutes`; eine bald ablaufende PIM-Aktivierung nur mit `-RenewExpiringRole`. Ist Global Administrator schon die Rolle des Members, wird er nur einmal aktiviert, und es erscheint keine zweite WARNING. Scheitert die Aktivierung oder die Anmeldung, wird nichts beendet; der Member bleibt Ready, die bestätigte und alle folgenden Beziehungen zählen als `TerminationSkipped`, und eine WARNING nennt die fehlende Voraussetzung. Scheitert nach einem `selfDeactivate` die Neuaktivierung, ist der Member **Failed** (`Rolle deaktiviert, Neuaktivierung fehlgeschlagen`), und es wird nichts mehr gefragt. `RoleActivated` zeigt weiterhin eine in PIM vorgenommene Aktivierung.

**Schutz vor Selbstaussperrung** (Weg über Delegation: Die Rolle kommt aus einer Beziehung). Vor jedem Beenden prüft das Skript an den Snapshots der **verbleibenden aktiven Beziehungen** (auch der in diesem Lauf angelegten oder erneuerten), ob sie jede Rolle des Kontos noch gewähren: die Rolle des Members und die Rolle zum Beenden. Täte das keine, wird diese Beziehung **nicht** beendet, und die Meldung nennt den Grund. Beziehungen, die eine solche Rolle gewähren, kommen zuletzt; die letzte davon bleibt, wenn keine andere Beziehung die Rolle gewährt. Ob das Konto Mitglied der Gruppe ist, die die Rolle erhält, sieht das Skript nicht: Der Schutz rechnet nur mit den Snapshots. Für das Konto aus PIM gibt es keinen solchen Schutz, denn seine Rolle kommt nicht aus einer Beziehung.

**Ergebnis.** `Terminated` zählt beendete Beziehungen, `TerminationFailed` nur tatsächlich versuchte Beendigungen, deren PATCH oder Master-Prüfung fehlschlug. `TerminationSkipped` zählt Kandidaten, die wegen fehlender Voraussetzung, Selbstaussperrung oder einer bei der erneuten Prüfung geänderten Lage nicht versucht wurden. `TerminationDeclined` zählt Kandidaten, bei denen der Operator nicht die richtigen 8 Zeichen eingegeben hat (Antwort Nein). Eine abgelehnte Beziehung bleibt aktiv, der Member bleibt **Ready**, und die Zusammenfassung nennt sie als `<Member>: nicht beendet (Antwort Nein): <Beziehung>`. Ein fehlgeschlagenes PATCH oder eine fehlgeschlagene Prüfung macht den Member **Failed**; fehlende Scope/Rolle und Selbstaussperrung sind eine WARNING und lassen ihn **Ready**. Angelegte und angenommene Requests bleiben bestehen. Hat die Tenant-Gruppe keine Templates und wurden Kandidaten erfolgreich beendet oder übersprungen, ist der Member **Ready**, mit einer WARNING, dass die Gruppe keine Templates hat. Wurde dort nichts beendet und nichts übersprungen (etwa weil der Operator alle Kandidaten abgelehnt hat), bleibt der Member wie bisher **Failed** mit dem Hinweis auf fehlende Templates.

**Prüfung nach dem Beenden.** Nach der letzten Beendigung liest das Skript die aktiven Beziehungen des Members im Master erneut und schreibt je beendeter Beziehung eine Zeile:

```text
<Member>: Nach dem Beenden von Beziehung <id> (policyId '<policyId>', Template (keines)) (Prüfung anhand der Snapshots der verbleibenden aktiven Beziehungen, keine Abfrage der Rollenzuweisungen im Member): Rollen, die weiterhin über aktive Beziehungen gewährt werden: <Liste|keine>. Rollen, die entfallen sind: <Liste|keine>.
```

Die Prüfung vergleicht nur die **Snapshots** (`roleTemplates`) der beendeten Beziehung mit denen der verbleibenden aktiven Beziehungen. Sie liest **nicht** die Rollenzuweisungen im Member und belegt nicht, dass eine Rolle dort tatsächlich entfernt wurde. Scheitert das Lesen, erscheint nur eine WARNING; das Ergebnis des Members ändert sich nicht.

| Meldung (Auszug) | Bedeutung | Maßnahme |
| --- | --- | --- |
| `Voraussetzung zum Beenden nicht erfüllt im Tenant ...` | Scope, Rolle oder Sitzungsrestlaufzeit fehlt; es wurde nichts gefragt und nichts beendet. Der Member bleibt Ready, Kandidaten werden als `TerminationSkipped` gezählt. | Ursache beheben, Lauf wiederholen. |
| `Beziehungen werden in '<tenant>' ... nicht beendet: Das Token des Kontos ... enthält weder 'Tenant Governance Relationship Administrator' noch 'Global Administrator' (Claim wids)` | Delegation: keine der beiden Rollen im Token. | Das Template der Beziehung muss die Rolle der Master-Gruppe gewähren; Mitgliedschaft prüfen, neu anmelden. |
| `... besitzt dort weder eine aktive noch eine in PIM aktivierbare Zuweisung für 'Tenant Governance Relationship Administrator' oder 'Global Administrator'` | PIM-Weg: keine der beiden Rollen. | Rolle zuweisen oder als berechtigt vergeben. |
| `Selbstaussperrung: Nach dem Beenden gewährt keine verbleibende aktive Beziehung (Snapshot) mehr die Rolle ...` | Der Schutz verhinderte das Beenden. Die Beziehung zählt als `TerminationSkipped`; der Member bleibt Ready. | Erst eine andere Beziehung herstellen, die die Rolle gewährt, oder bewusst im Portal beenden. |
| `PATCH abgelehnt: HTTP ..., error.code='...', error.message='...'` | Graph lehnte `status = terminated` ab. Kein Rückfall auf beta. | Meldung prüfen (Rolle, Scope, Zustand der Beziehung). |
| `PATCH gesendet, aber die Beziehung ist nach N Sekunden im Master noch aktiv (Propagation-Timeout)` | Der Master zeigt den neuen Status noch nicht. | Im Master prüfen (`GET governanceRelationships`), notfalls `-TimeoutMinutes` erhöhen. |
| `Phase 2 meldet Probleme beim Anlegen, bei der Annahme oder bei der Prüfung der Requests; es wird nichts gefragt und nichts beendet.` | Vorherige Requests sind fehlgeschlagen; Kandidaten zählen als `TerminationSkipped`. | Probleme beheben, Lauf wiederholen. |
| `Die aktiven Beziehungen konnten in der Phase BEENDEN im Master nicht erneut gelesen werden ...` | Lesefehler vor der Frage; es wird nichts beendet. | Ursache beheben, Lauf wiederholen. |
| `<Member>: <Beziehung>: Antwort '...', Ergebnis: übersprungen (Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall '...' mehr ...)` | Erneute Prüfung nach dem Ja: Ein Template oder die Beziehung hat sich seit der Frage geändert. Zählt als `TerminationSkipped`; der Member bleibt Ready. | Lage im Master prüfen; bei Bedarf Lauf wiederholen. |
| `<Member>: <Beziehung>: Antwort '...', Ergebnis: übersprungen (Die Templates und Beziehungen konnten nach der Bestätigung im Master nicht erneut gelesen werden ...)` | Lesefehler bei der erneuten Prüfung nach dem Ja; es wird nichts beendet (`TerminationSkipped`). | Ursache beheben, Lauf wiederholen. |
| `Voraussetzung zum Beenden nicht erfüllt ... Es fehlt: zweite Anmeldung für die Rolle zum Beenden '...' fehlgeschlagen; das gehaltene Token bleibt in Gebrauch (...). Es wird nichts mehr gefragt und nichts beendet (Ergebnis: TerminationSkipped = N). Nicht beendet: ...` | Member-Konto: Die Rolle zum Beenden wurde nach der ersten Bestätigung aktiviert, aber die Anmeldung danach scheiterte. Phase 2 lief, es wurde nichts beendet; die Rolle bleibt in PIM aktiv. Der Member bleibt Ready. | Lauf wiederholen und die Anmeldung mit demselben Konto abschließen. |
| `<Member>: Rolle deaktiviert, Neuaktivierung fehlgeschlagen: ... Es wird nichts mehr gefragt und nichts beendet (Ergebnis: TerminationSkipped = N). Nicht beendet: ...` | Member-Konto mit `-RenewExpiringRole`: Die bald ablaufende Rolle zum Beenden wurde deaktiviert, die Neuaktivierung scheiterte. Der Member ist **Failed**. | Rolle im Entra Admin Center aktivieren, Lauf wiederholen. |
| `Die Rollen-ID von 'Tenant Governance Relationship Administrator' ist aus den Abfragen der Master-Sitzung nicht bekannt ... Zum Beenden wird ersatzweise 'Global Administrator' aus dem Token verwendet.` | Delegation: Keine Abfrage des Masters (Template, Snapshot, PIM) nennt die Rolle; ob `wids` sie enthält, lässt sich nicht prüfen. Das Skript nimmt Global Administrator aus dem Token (WARNING). | Die Rolle in ein Template aufnehmen, das der Master-Gruppe gewährt wird, und die Beziehung erneuern. |
| `<Member>: <Beziehung>: Eingabe '...' (erwartet: '...') — Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv.` | Falsche oder leere Eingabe; zählt als `TerminationDeclined`. Der Member bleibt Ready. | Keine; zum Beenden den Lauf wiederholen und die 8 Zeichen eingeben. |
| `<Member>: Nach dem Beenden von ... (Prüfung anhand der Snapshots ...): Rollen, die weiterhin ... gewährt werden: ... Rollen, die entfallen sind: ...` | Prüfung nach dem Beenden, nur anhand der Snapshots. | Bei Bedarf die Rollenzuweisungen im Member im Portal prüfen. |
| `Prüfung nach dem Beenden: Die aktiven Beziehungen konnten im Master nicht erneut gelesen werden ...` | Die Prüfung nach dem Beenden entfällt; das Ergebnis bleibt. | Im Master prüfen ([Prüfen in Microsoft Graph](#prüfen-in-microsoft-graph)). |

**Live getestet** (ein Lauf des Benutzers; ein Member, zwei Orphans): Ein **Master-Konto per Delegation** mit **Global Administrator** aus `wids` (Rückfall, WARNING) hat zwei verwaiste Beziehungen beendet. Geprüft sind dabei:

- die **getippte Bestätigung** (erste 8 Zeichen der Beziehungs-ID) je Beziehung;
- `PATCH /directory/tenantGovernance/governanceRelationships/{id}` mit `{ "status": "terminated" }` auf **v1.0**, ausgeführt im Member von einem **delegierten Global Administrator**;
- die **Prüfung im Master**: Die Beziehungen waren danach nicht mehr `active`;
- die **Reihenfolge des Schutzes vor Selbstaussperrung**: Die Beziehung, die die Rolle der Sitzung trug, kam zuletzt.

Ergebnis: `Terminated = 2`, Status Ready. Den Statuscode der Antwort wertet das Skript nicht aus, und die Propagationszeit wurde nicht gemessen.

**Nicht getestet** (nur live zu klären; offline getestet ist das Verhalten des Skripts gegen nachgebildete Antworten):

- **Tenant Governance Relationship Administrator aus einem Template.** Ob die Rolle über die Delegation in `wids` erscheint, wenn das Template der Beziehung sie der Master-Gruppe gewährt, und ob sie für `PATCH status = terminated` genügt. Die Rollen-ID kennt das Skript nur, wenn ein Template, ein Snapshot oder eine PIM-Zuweisung des Master-Kontos die Rolle nennt; sonst erscheint die WARNING zur unbekannten Rollen-ID, und es bleibt beim Rückfall auf Global Administrator.
- **Ein Member-Konto, das die Rolle zum Beenden in PIM aktiviert.** Die Aktivierung nach der ersten Bestätigung, die einzige weitere Anmeldung danach, ob deren Token beide Rollen trägt, und die Erneuerung einer bald ablaufenden Rolle zum Beenden.
- **Werden die Rollen im Member tatsächlich entfernt?** Die Prüfung nach dem Beenden rechnet nur mit den Snapshots; die Rollenzuweisungen im Member liest das Skript nicht.
- **Leere Beziehungen (Empty) live**: Klassifizierung, Rückfrage und Beenden gegen einen echten Tenant.
- **Statuscode und Antwort** von `PATCH`. Die Dokumentation zu `Update governanceRelationship` (v1.0) nennt `200 OK` mit der aktualisierten Beziehung; das Skript wertet die Antwort nicht aus und prüft den Status im Master.
- **Propagationszeit** bis der Master die Beziehung nicht mehr als `active` zeigt, und welcher Status dann steht.
- **Genügt Tenant Governance Administrator zum Beenden?** Die Dokumentation zu `Update governanceRelationship` (v1.0) nennt neben dem Relationship Administrator auch ihn als unterstützte Rolle. Die Vorgabe (Lennart) lautet: genügt nicht, keine Alternative; das Skript folgt der Vorgabe. Stammt sie aus einer Ablehnung im Live-Betrieb, ist nichts zu tun; sonst wäre zu prüfen, ob die Rolle des Members zum Beenden ausreicht.
- **Die zusätzliche Rollen-ID** `08372b87-7d02-482a-9e02-fb03ea5fe193` im delegierten Token: Das Skript kennt sie nicht (keine festen IDs). Das Log nennt die Rollen-IDs im Token und die der Master-Sitzung; steht sie dort neben der erwarteten Rolle, ist zu klären, welche Rolle das ist.
- Ob die Liste der Beziehungen die `roleTemplates` im `policySnapshot` immer liefert (Grundlage des Schutzes vor Selbstaussperrung, der Zeilen zur Abdeckung und der Prüfung nach dem Beenden). Dass die Reihenfolge im Live-Lauf stimmte, deutet darauf hin; einzeln geprüft ist das Feld nicht.
- **`creationDateTime`** der Beziehung auf v1.0: Name und Format des Feldes. Fehlt es, steht `erstellt: nicht verfügbar`.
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

**Laufzeitstatus.** Nach jeder regulären PIM-Rollenauflösung erscheinen getrennt `Rolle '<Rolle>' aktiviert.|erneuert.|ist bereits aktiv.`, `Rollenaktivierung: HH:mm–HH:mm Uhr` und `Aktuelles Token gültig für weitere N Minuten.`. Rollen über Delegation behalten die bisherige Tokenzeile `Rolle '<Rolle>' (Delegation): Restlaufzeit N min (begrenzt durch: Token)`.

**Zusammenfassung.** Eine Tabelle je Member (`Status`, `Created`, `Renewed`, `Current`, `Orphans`, `Terminated`, `TerminationSkipped`, `Abgelehnt`, `Dauer`; `Failed` rot, `Planned` gelb, `Ready` grün). `Abgelehnt` ist `TerminationDeclined`. Darunter steht je abgelehnter Beziehung `<Member>: nicht beendet (Antwort Nein): Beziehung <id> (policyId '...', Template ...)` und die Zeile `Anmeldungen: N (Master a, Member b)`. Die Schlusszeile nennt nur die Schritte, die tatsächlich liefen (`Abgleich`, `Requests`, `Annahme`, `Beenden`), und die Zahl der Member je Status, etwa `Phasen abgeschlossen: Abgleich, Requests, Annahme, Beenden. Ergebnis: 1 Ready.` Ohne `-ConfigurationPath` bleibt sie `Phase 1 abgeschlossen: ...`. Danach liefert das Skript dieselben Ergebnisobjekte wie zuvor, ergänzt um `TerminationDeclined` ([Ergebnis lesen](#ergebnis-lesen)).

**Einzelheiten und `-Diagnostic`.** Wo eine kürzere Zeile eine ausführliche ersetzt, steht die ausführliche nur in der Logdatei, auf der Konsole nur mit `-Diagnostic` (gedämpft grau): die Lesezugriffe (`Governance-Lesezugriff ...: HTTP 200`, der erwartete `HTTP 403` vor der Aktivierung), die Rollen im Token, die Aktivierungsdauer, die Tabelle des Template-Plans, `Signed in as ...` und die lange Zeile zum Rückfall auf beta. Der Rückfall auf beta erscheint auf der Konsole einmal je Lauf als eine kurze Zeile (`Request über beta angelegt`).

**Logdatei.** Klartext in UTF-8, ohne Farb-, Rahmen- und Symbolzeichen. Sie enthält dieselben Zeilen wie zuvor und die neuen. Ein Banner steht als `=== TITEL ===` (Schritt: `--- TITEL ---`), Zähler und Einrückung stehen nur auf der Konsole.

## Ergebnis lesen

| Status | Bedeutung | Nächster Schritt |
| --- | --- | --- |
| Invited | Einladung im Master bestätigt. Nur ohne `-ConfigurationPath`; Phase 2 lief nicht. | Lauf mit `-ConfigurationPath`. |
| Ready | Mit `-ConfigurationPath`: alle verwalteten Templates sind hergestellt oder aktuell. Ohne: eine aktive Beziehung besteht, Anmeldung und Rolle sind bestätigt. | Keiner. |
| Pending | Mindestens ein gültiger Governance Request bleibt offen; kein technischer Verarbeitungsfehler liegt vor. | Mit der historischen Direktaktion `-Action 7` oder erneut mit dem End-to-End-Lauf bestätigen. |
| Planned | Nur mit `-WhatIf`: hier würde das Skript schreiben. | Lauf ohne `-WhatIf`. |
| Failed | Fehler bei genau diesem Member. Meldung in der Konsole und in `Message`. | Ursache beheben, Member erneut starten. |

Zählwerte je Member: `Created` und `Renewed` (erst nach der Prüfung; sie zählen Beziehungen, nicht Rollen), `Current`, `Pending` (offene Requests), `Orphans`, `Empty`, `Terminated`, `TerminationFailed` (versuchte, aber fehlgeschlagene Beendigungen), `TerminationSkipped` (wegen fehlender Voraussetzung oder Selbstaussperrung nicht versucht) und `TerminationDeclined` (vom Operator abgelehnt, Antwort Nein). `Templates` und `TemplateCount` zeigen die ermittelten Templates. `RoleUsed` und `RoleActivated` nennen die verwendete Rolle und ob das Skript sie aktiviert oder erneuert hat (auch die Rolle zum Beenden). Bei einem Master-Konto, dessen Rolle aus dem Token kommt, steht in `RoleUsed` `<Rolle> (Delegation)` und `RoleActivated` ist `false` ([Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap)).

Ein erneuter Lauf ist gefahrlos, auch nach einem Abbruch: Es bleibt kein lokaler Zustand zurück. Hergestellte Templates sind Current und werden nicht erneut angefordert. Fehlgeschlagene Member lassen sich allein wiederholen: `-GovernedTenantFqdn` nennt nur diese Member.

Die Konsole zeigt am Ende zusätzlich die farbige Zusammenfassung ([Konsolenausgabe](#konsolenausgabe)); sie liest die Ergebnisobjekte nur und ändert sie nicht.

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
| Master (interaktives Toolkit und übrige fokussierte Skripte) | `TenantGovernance-Setting.Read.All`, `TenantGovernance-Invitation.Read.All`, `TenantGovernance-Relationship.Read.All`, `TenantGovernance-Request.ReadWrite.All`, `TenantGovernance-PolicyTemplate.Read.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` |
| Master (direktes `Get-GovernanceTemplate.ps1`) | `TenantGovernance-PolicyTemplate.Read.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` |
| Master (direktes `Remove-GovernanceRelationshipCandidate.ps1`, Option `[6]`) | `TenantGovernance-Relationship.Read.All`, `TenantGovernance-Request.ReadWrite.All`, `TenantGovernance-PolicyTemplate.Read.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` (Leseumfang von Option `[4]`) |
| Member | `TenantGovernance-Invitation.ReadWrite.All`, `TenantGovernance-Request.ReadWrite.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read` |
| Member (sichtbare Option `[6]`, Beziehungsverwaltung) | `TenantGovernance-Relationship.ReadWrite.All`, `RoleEligibilitySchedule.Read.Directory`, `RoleAssignmentSchedule.ReadWrite.Directory`, `User.Read`; keine Einladungs-, Request- oder Settings-Scopes und keine Settings-Prüfung. |
| Member, **optional** | `TenantGovernance-Relationship.ReadWrite.All`: nur zum Beenden einer Beziehung. Fehlt der Scope im Token, schlägt die Anmeldung nicht fehl, und alles außer dem Beenden läuft. Liegen Kandidaten vor, erscheint vor jeder Frage eine WARNING (Tenant, Konto, Scope, Kandidaten); nichts wird gefragt oder beendet, die Kandidaten zählen als `TerminationSkipped`, der Member bleibt Ready. Weil das Skript mit `.default` anmeldet, gehört der Scope in dieselbe Einwilligung wie die übrigen Scopes des Members. |

`RoleAssignmentSchedule.ReadWrite.Directory` beschreibt Entra als Lesen, Aktualisieren und Löschen aktiver Rollenzuweisungen. Das Skript nutzt es nur für die Prüfung der aktiven Rolle, für `selfActivate` und, nur mit `-RenewExpiringRole`, für `selfDeactivate`. Die PIM-Richtlinie einer Rolle liest das Skript nie; dafür gibt es keinen Scope.

| Aufruf | Version | Tenant |
| --- | --- | --- |
| `GET /me` | v1.0 | Master, Member |
| `GET .../roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `GET .../roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')` | v1.0 | Master, Member |
| `POST /roleManagement/directory/roleAssignmentScheduleRequests` (selfActivate, selfDeactivate nur bei der Erneuerung mit `-RenewExpiringRole`) | v1.0 | Master, Member |
| `GET /directory/tenantGovernance/settings` | v1.0 | Master |
| `GET .../governanceRelationships`, `GET .../governancePolicyTemplates` | v1.0 | Master |
| `GET .../governanceRelationships/{id}`, `GET .../governancePolicyTemplates/{id}` (Option `[6]`: Revalidierung, Orphan-Nachweis per HTTP 404, Empty-Nachlesen, strenge Verifikation) | v1.0 | Master |
| `GET`, `POST .../governanceInvitations` | v1.0 | Master (GET), Member (GET, POST) |
| `GET .../governanceRequests` | v1.0 | Master, Member |
| `POST .../governanceRequests` | v1.0, Rückfall beta | Master |
| `PATCH .../governanceRequests/{id}` (accepted) | v1.0 | Member |
| `PATCH .../governanceRelationships/{id}` (`{ "status": "terminated" }`, nur nach einem ausdrücklichen Ja; Option `[6]` zusätzlich mit `client-request-id`) | v1.0, **kein** Rückfall auf beta | Member |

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
- Ein vorhandener offener Request (PendingRequest) wird weder ersetzt noch neu angelegt. Die historische Direktaktion `-Action 6` meldet ihn als Pending; die historische Direktaktion `-Action 7` und der End-to-End-Ablauf können ihn bestätigen. Ablehnung oder Anhalten bleibt ein gültiger Status Pending, kein technischer Fehler.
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
- **Beenden verwaister Beziehungen** (ein Lauf des Benutzers, ein Member, zwei Orphans): Ein Master-Konto per Delegation mit **Global Administrator** aus `wids` (Rückfall mit WARNING) hat beide beendet. Getestet: die **getippte Bestätigung** (erste 8 Zeichen der Beziehungs-ID), `PATCH ... { "status": "terminated" }` auf **v1.0** mit einem **delegierten Global Administrator**, die **Prüfung im Master** (danach nicht mehr `active`) und die **Reihenfolge des Schutzes vor Selbstaussperrung** (die Beziehung mit der Rolle der Sitzung zuletzt). Ergebnis `Terminated = 2`, Ready. Statuscode und Propagationszeit wurden nicht gemessen.

**Offline getestet** (Pester mit simulierten Tenants): alle Klassen des Abgleichs, Rollenwahl für Master und Member, zweite Anmeldung, falsches Konto, falscher Tenant, fehlende Scopes, `-WhatIf`, Fehler bei einem Member ohne Abbruch des Stapels, keine Tokens in Ausgabe, Log und Ergebnis. Die Aktivierung ohne eigene Dauer (kein `scheduleInfo`, Restlaufzeit aus dem Ende der entstehenden Zuweisung) und mit `-RoleActivationDurationMinutes` (`scheduleInfo` mit der Dauer), für Master, Member und den Global-Administrator-Rückfall; der Stopp mit `Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben` bei HTTP 400 wegen der Dauer (ohne zweiten Versuch und ohne geratenen Wert); die Ablehnung einer vorgegebenen Dauer durch `ExpirationRule` mit der Antwort des Tenants; dass das Skript die PIM-Richtlinie nie liest. Die Erneuerung einer bald ablaufenden Rolle mit `-RenewExpiringRole` für Master, Member und den Global-Administrator-Rückfall (Erneuerung vor dem ersten Governance-Aufruf, zweite Anmeldung, Stopp ohne den Schalter mit dem Hinweis, im Portal zu deaktivieren, Stopp bei `Assigned`, bei weniger als 5 Minuten seit dem Beginn und bei unbekanntem `assignmentType`, fehlgeschlagenes `selfDeactivate`, von der ExpirationRule abgelehntes `selfActivate`, eine verlangte Dauer bei der Neuaktivierung, `-WhatIf`). Die Form der Graph-Antworten ist dabei nachgebildet. Ein Master-Konto im Member (Delegation): die Rolle aus `wids` für Tenant Governance Administrator und, mit WARNING und in der festen Reihenfolge, für Global Administrator, ohne `/me`, PIM-Aufruf, Aktivierung und zweite Anmeldung; die Restlaufzeit allein aus `exp` mit der 15-Minuten-Regel; `RoleUsed` mit `(Delegation)` und `RoleActivated` `false`; der Stopp mit der Meldung bei einer Rolle, die nicht im Token steht (mit dem Log der Rollen-IDs im Token); der Weg über die HTTP-400-Antwort, wenn das Token keinen `idp` trägt; ein Member-Konto mit Benutzerobjekt und jedes andere Konto (Gast eines dritten Tenants, Microsoft-Konto) unverändert über PIM, auch mit der Rolle schon im Token; die Rollen-IDs aus den Abfragen der Master-Sitzung (PIM-Zuweisungen, Snapshots der Beziehungen, Templates) und ihre Leerung je Lauf; `-WhatIf`; keine Tokens in Log und Ergebnis. Das Beenden verwaister und leerer Beziehungen: die Auswahl (Orphan und Empty mit `approvedByAdmin`; nie OtherGroup, `default`, `addOnTenant`; nichts ohne gelesene Template-Liste; auch eine Gruppe ohne Template), der Wortlaut der Rückfrage, Vorgabe Nein, die Zusatzzeile, `-WhatIf` (nur Auflistung), `-Confirm:$false` und eine nicht interaktive Sitzung (nichts gefragt, nichts beendet, WARNING), die Reihenfolge (Fragen erst nach Anmeldung, Request-Annahme und Prüfung; Beenden zuletzt), die Rolle zum Beenden über Delegation (Relationship Administrator ohne WARNING, auch wenn `wids` zusätzlich Global Administrator enthält; Global Administrator mit WARNING; unbekannte ID des Relationship Administrator mit eigener WARNING und Rückfall auf Global Administrator; Tenant Governance Administrator allein reicht nicht) und über PIM (Reihenfolge Relationship Administrator aktiv, berechtigt, Global Administrator aktiv, berechtigt; keine Aktivierung vor der ersten richtig getippten Bestätigung, auch nicht bei Nein; beide Rollen berechtigt mit genau einer weiteren Anmeldung in BEENDEN; dieselbe Rolle nur einmal; Ablauf der Rolle; fehlgeschlagene Aktivierung; deaktivierte, nicht wieder aktivierte Rolle als Failed; keine Rolle: eine Meldung und `TerminationSkipped`), leere Beziehungen (kein Request zur Erneuerung, Angebot und Beenden mit `leeres Template <Name>`; ein leeres Template ohne Beziehung bekommt weder Request noch Frage), die Prüfung nach dem Beenden anhand der Snapshots, `TerminationDeclined` mit der Spalte `Abgelehnt` und den Zeilen `nicht beendet`, `Hinweis` und der Zähler `Beenden n von m` je einmal, `creationDateTime` in UTC und Ortszeit oder `erstellt: nicht verfügbar`, die Schlusszeile mit den gelaufenen Phasen, der fehlende optionale Scope, ein abgelehnter PATCH (Status, `error.code`, `error.message`, kein beta), die Prüfung im Master mit Timeout, der Schutz vor Selbstaussperrung (Rollenwahl nach Snapshot, Reihenfolge, letzte Beziehung), die Zählwerte `Terminated`, `TerminationFailed`, `TerminationSkipped` und `TerminationDeclined`, Ready mit WARNING bei einer Gruppe ohne Template, die erneute Prüfung an frisch gelesenen Templates vor dem Beenden (Empty mit inzwischen gefüllten Rollen, Orphan mit jetzt vorhandenem Template, geänderte `policyId`, nicht mehr aktive Beziehung, Lesefehler, kein Template geliefert), eine gescheiterte zweite Anmeldung, die nur die Rolle zum Beenden betrifft (der Member läuft mit Phase 2 weiter), die Erkennung einer nicht interaktiven Sitzung (ohne Benutzeroberfläche, `-NonInteractive`, umgeleitete Eingabe der Konsole) und dass keine Tokens in Log, Meldung oder Ergebnis stehen. Die Konsolenausgabe (mit nachgebildeter Konsole, nicht in einem echten Terminal): Banner und Zuordnung der Symbole zu den Levels, der ASCII-Rückfall bei umgeleiteter Ausgabe, mit `NO_COLOR`, `TERM=dumb`, unbekanntem Host und nicht abbildender Kodierung, dass kein Farb- oder Rahmenzeichen in der Logdatei steht, der Rahmen mit den Gruppennamen des Snapshots (auch mit fehlendem Namen), die Zusammenfassung mit der Zeile `Anmeldungen`, der Hinweis vor jeder Anmeldung, die einmalige Zeile zum Rückfall auf beta, `aktiv (Version v)` ohne `Stale` nach einer Erneuerung, die Detailzeilen (nur Logdatei, mit `-Diagnostic` auch Konsole), dass keine Tokens in der Konsolenausgabe stehen und dass die Ergebnisobjekte unverändert bleiben.

**Nicht getestet:**

- **Sichtbare Option `[6]` live.** Offline getestet sind die Empty-Schutzregel (nicht gelieferte oder fehlerhafte Rollen- und Anwendungsdaten), die Klassifizierungsrangfolge, der Inventarnachweis, der Plan mit dem nachgebildeten Member001 (genau ein Orphan `c93dc7e9`, `OtherGroup` `e9527583` ausgeschlossen), die Konsistenzprüfung, die Revalidierung per exakter ID, die strenge Verifikation (`terminated`, HTTP 404, `terminationRequestedByGoverningTenant`, `unknownFutureValue`, Identitätsabweichung, Lesefehler), die PATCH-Klassifizierung, genau ein PATCH mit `client-request-id`, die verzögerte Rollenbereitstellung, Trägerreihenfolge und Selbstaussperrung, `[F]`/`[A]`/`[S]`, `-WhatIf`, `-Confirm:$false` und nicht interaktive Läufe ohne Member-Anmeldung, die Ergebnisverträge sowie 1, 10 und 800 Member. Live offen sind die Beendigung von `c93dc7e9`, Statuscode und Propagationszeit der Verifikation sowie ob Snapshots live stets beide Zuweisungssammlungen und `governedTenantCanTerminate` liefern.
- Stale (Erneuerung einer bestehenden Beziehung nach einer Template-Änderung) im Skript.
- Mehrere Templates und mehrere Member in einem Lauf.
- Die Gruppen Inhouse (`Atr`) und Resource (`Rss`).
- PendingRequest und Empty im echten Tenant. Orphan ist live erkannt und beendet worden (siehe oben).
- Rückfall auf Global Administrator, Rollen aus einer Gruppenzuweisung (`GOV-PIE-*`), PIM-Richtlinien mit Genehmigung oder Ticket.
- **`selfActivate` ohne `scheduleInfo` live.** Dass der Tenant einen Request ohne Dauer annimmt und welche Dauer er dann festlegt, ist nicht geprüft; die bisherigen Live-Läufe aktivierten mit einer Dauer (Standard 60 Minuten der Vorgängerversion). Die Dokumentation von Microsoft zeigt `scheduleInfo` im Beispiel für `selfActivate`. Auch der Wortlaut der Ablehnung ist offen: das Skript erkennt sie an HTTP 400 mit `ExpirationRule`, `scheduleInfo`, `expiration`, `duration` oder `Dauer` im Text; eine andere Ablehnung zeigt es mit der Antwort des Tenants, aber ohne den Hinweis auf `-RoleActivationDurationMinutes`.
- Die Erneuerung einer Rolle live: `selfDeactivate` ohne `scheduleInfo`, das Verschwinden der aktiven Zuweisung und die Neuaktivierung unmittelbar danach, die 5-Minuten-Grenze von PIM (`ActiveDurationTooShort`), und dass `assignmentType = Activated` live genau die PIM-Aktivierungen kennzeichnet, auch bei gruppenbasierter Berechtigung. Die Dokumentation von Microsoft nennt nur `Assigned` oder `Activated` und für Aktivierungen die verknüpfte Berechtigung (`activatedUsing`); das Skript fragt `activatedUsing` nicht ab.
- Conditional Access mit der Anmeldung über die Engine, Rolle ohne Enddatum, Tokenlaufzeit über 90 Minuten.
- **Ein Master-Konto im Member live (GDAP).** Der Inhalt von `wids` und der Claim `idp` eines delegierten Tokens sowie der Lesezugriff auf die Tenant-Governance-API, die Einladung und die Annahme (`PATCH`) mit einem delegierten Global Administrator sind nicht einzeln geprüft. Im Live-Lauf zum Beenden trug das Token Global Administrator in `wids`, und das Skript hat ihn als Rolle zum Beenden verwendet. Einzelheiten stehen in [Anmeldung mit einem Master-Konto (GDAP)](#anmeldung-mit-einem-master-konto-gdap).
- Ob `-Confirm:$false` und die Rückfrage in jeder Konsole wie erwartet arbeiten.
- **Beenden: was live noch offen ist.** Tenant Governance Relationship Administrator aus einem Template (über Delegation in `wids`), ein Member-Konto, das die Rolle zum Beenden in PIM aktiviert, ob die Rollen im Member tatsächlich entfernt werden (die Prüfung danach rechnet nur mit Snapshots), leere Beziehungen (Empty) live, außerdem Statuscode der Antwort, Propagationszeit, `creationDateTime` und die zusätzliche Rollen-ID im delegierten Token. Live getestet ist das Beenden zweier Orphans mit einem delegierten Global Administrator (siehe oben). Einzelheiten stehen in [Beenden verwaister und leerer Beziehungen](#beenden-verwaister-und-leerer-beziehungen).
- **Konsolenausgabe in echten Terminals.** Ob Symbole, Rahmen und Farben in Windows Terminal, in der Konsole von Windows, im Terminal von VS Code und unter ConPTY wie erwartet erscheinen, hängt von der Schriftart und vom Host ab und ist nur mit nachgebildeten Werten geprüft (die Erkennung `Get-ConsoleStyle`). Die Auswahl des Unicode-Modus beruht auf dem Hostnamen (`ConsoleHost`, `Visual Studio Code Host`) und, unter Linux und macOS, auf der Ausgabekodierung. Die Breite der Banner ist fest (60 Zeichen); in einem schmaleren Fenster bricht die Zeile um.
- **Welches Feld des Snapshots den Gruppennamen trägt.** Das Skript nimmt `groupDisplayName` der Rollenzuweisung an (so liefert das Template im Master), sonst `group.displayName`, sonst die Gruppen-ID. Wie der Snapshot der Anfrage im Member den Namen live liefert, ist nicht geprüft.

## Offene Entscheidungen

- Beta für das Anlegen der Requests: v1.0 lehnt den Schlüssel live ab. Reihenfolge und Dauer der Abhängigkeit mit Lennart klären.
- Umgang mit leeren Templates: Die Beziehung bleibt ohne Rollen aktiv, bis der Operator das Beenden bestätigt (Rückfrage, Vorgabe Nein).
- Soll `RoleAssignmentSchedule.ReadWrite.Directory` im Consent bleiben, oder aktivieren Operatoren die Rolle immer vorher im Portal?
- Aktivierungsdauer: Atruvia nennt 2 Stunden. Das Skript sendet ohne `-RoleActivationDurationMinutes` keine Dauer und liest die PIM-Richtlinie nie; ob die Rolleneinstellungen der Tenants dann 2 Stunden ergeben, ist live zu prüfen.
- Erneuerung einer Rolle: Das Skript prüft vor `selfDeactivate` weder die Berechtigung (eligible, Ende der Berechtigung) noch die PIM-Richtlinie. Scheitert die Neuaktivierung, ist die Rolle deaktiviert. Soll `-RenewExpiringRole` deshalb `-RoleActivationDurationMinutes` verlangen, falls ein Tenant ohne Dauer ablehnt?
- Schriftliche Bestätigung für die Engine und für die Weiterverwendung des beta-Endpunkts.
