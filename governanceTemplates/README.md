# Governance Templates

## Automatisierte Template-Erstellung

Das Skript `New-GovernancePolicyTemplate.ps1` gleicht die Governance Policy Templates (`tenantGovernancePolicyTemplate`) des Governance Tenants mit dem aktuellen GDAP-Deployment-Zustand ab. Es erstellt, aktualisiert und leert Templates und verwendet leere Templates wieder; Templates werden nicht gelöscht. Das Skript arbeitet nur im Governance Tenant und nutzt den Microsoft-Graph-beta-Endpunkt (siehe Grenzen).

### Eingaben

- **Soll-Zustand**: `CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` (Ausgabe von `Deploy-GdapPimGroups.ps1`), üblicherweise unter `gdap\<Tenant>\current\`. Je Rolle werden `roleName`, `roleTemplateId`, `eamTierLevelTagValue` und `roleAssignableSecurityGroupObjectId` erwartet.
- **Ist-Zustand**: alle Templates des Governance Tenants. Sie werden bei jedem Lauf aus Microsoft Graph gelesen, nicht aus den lokalen JSON-Dateien.

### Voraussetzungen

- PowerShell 7.2 oder neuer und das Modul `Microsoft.Graph.Authentication`.
- Die role-assignable Gruppen existieren; `Deploy-GdapPimGroups.ps1` trägt ihre Object IDs in das Current Deployment ein.
- Eine delegierte Anmeldung im Governance Tenant mit der Berechtigung `TenantGovernance-PolicyTemplate.ReadWrite.All` (siehe Anmeldung und Berechtigung).

### Aufruf

```powershell
$params = @{
    TenantFqdn            = '6hys28.onmicrosoft.com'
    CurrentDeploymentPath = '.\gdap\6hys28.onmicrosoft.com\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json'
    TemplateDirectory     = '.\governanceTemplates\6hys28.onmicrosoft.com'
    TenantGroup           = 'Bnk'
}

.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @params
```

Vorschau ohne Änderungen:

```powershell
.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @params -WhatIf
```

| Parameter | Pflicht | Bedeutung |
| --- | --- | --- |
| `-TenantFqdn` | ja | FQDN des Governance Tenants (Anmeldung und Templates). |
| `-CurrentDeploymentPath` | ja | Pfad zur CurrentDeployment-Datei; die Datei muss existieren. |
| `-TemplateDirectory` | ja | Vorhandenes Verzeichnis für die JSON-Kopien der geschriebenen Templates. |
| `-TenantGroup` | nein | Kennung der Tenant-Gruppe (Standard `Bnk`); Bestandteil des Template-Namens und Auswahlkriterium der verwalteten Templates. |
| `-NewTemplateDescription` | nein | Beschreibung neu angelegter Templates; bestehende Beschreibungen bleiben erhalten. |
| `-NonInteractive` | nein | Verhindert die interaktive Anmeldung (siehe Anmeldung und Berechtigung). |
| `-LogPath` | nein | Pfad einer Logdatei (siehe Validierung, Wiederholung und Protokollierung). |
| `-WhatIf`, `-Confirm` | nein | Vorschau bzw. Bestätigung je Änderung. |

### Namenskonvention

```text
<TenantGroup>-Tier<Tier>-<Teil>

Bsp.:
Bnk-Tier0-01
Bnk-Tier0-02
Bnk-Tier1-01
Bnk-Tier1-02
```

- **Tier**: `eamTierLevelTagValue` (`0` = ControlPlane, `1` = ManagementPlane).
- **Teil**: zweistellige Nummer innerhalb des Tiers; ein neues Template erhält die höchste vorhandene Teilnummer plus eins.
- Die `primaryGovernanceCategory` bleibt informativ und steuert die Gruppierung **nicht**.
- **Handshake**: `governanceRelationships\Invoke-GovernanceRelationship.ps1` liest die Templates des Masters aus Graph (nie aus diesem Ordner) und verwaltet nur Namen der Form `<TenantGroup>-Tier<Tier>-<Teil>` (ohne Beachtung der Groß-/Kleinschreibung). Das Präfix je Tenant-Gruppe der Konfiguration `governanceRelationships.json` ist `Bnk` (`tenantGroupBank`), `Atr` (`tenantGroupInhouse`) und `Rss` (`tenantGroupResource`); es wird hier mit `-TenantGroup` gesetzt. Altnamen wie `Bnk-Tier0-Global` verwaltet nur dieses Skript; der Handshake meldet sie als nicht verwaltet.

### Abgleich (Reconcile-Modell)

Es gibt **kein** manuelles `governanceTemplatePart`. Die Template-Zuordnung ergibt sich aus dem Abgleich von Soll- und Ist-Zustand:

1. Rollen (Einträge der CurrentDeployment-Datei) werden nach Tier gruppiert.
2. Bestehende Rollen werden über die `roleTemplateId` in ihren Templates wiedergefunden und **bleiben** dort (stabil). Rollen, die nicht mehr im Soll-Zustand stehen, werden aus ihrem Template entfernt.
3. Neue Rollen werden in der Reihenfolge ihrer `roleTemplateId` per First-Fit in das erste Template des Tiers mit weniger als zehn Rollen einsortiert (Templates nach Name sortiert, auch leere). Sind alle Templates voll, wird ein neues Template mit der nächsten Teilnummer angelegt.
4. Ein Template ohne Rolle wird geleert, nicht gelöscht, und später für neue Rollen wiederverwendet. Das gilt auch, wenn ein ganzer Tier entfällt.
5. Die Zuweisungen jedes Templates werden über eine Signatur mit dem Stand in Graph verglichen. Unveränderte Templates werden nicht geschrieben (kein Schreibaufruf, keine neue Version).

**Rollen und Zuweisungen**: Eine *Rolle* ist ein Eintrag der CurrentDeployment-Datei (`roleTemplateId`, `roleName`). Eine *Zuweisung* (`delegatedAdministrationRoleAssignments`) gehört zu einem Template und verbindet eine role-assignable Gruppe mit den Rollen dieser Gruppe in diesem Template. Rollen derselben Gruppe werden zu einer Zuweisung zusammengefasst, ein Template kann also mehrere Zuweisungen mit je mehreren Rollen enthalten. Gruppen werden über ihre Object ID referenziert (`group@odata.bind`); der Gruppenname wird weder gesendet noch verglichen. Die Signatur umfasst Gruppen-Object-ID, `roleTemplateId` und Rollenname. Die Obergrenze von zehn zählt Rollen, nicht Zuweisungen.

### Weitere Regeln

- **Verwaltete Templates**: nur Namen der Form `<TenantGroup>-Tier<n>...` (z. B. `Bnk-Tier0-01`; auch Altnamen wie `Bnk-Tier0-Global`). Andere Templates, auch anderer Tenant-Gruppen, und das System-Default-Template (`id == "default"`) bleiben unberührt; nicht verwaltete Namen werden protokolliert.
- **Graph-generierte Felder** (`id`, `version`, Zeitstempel) werden nie vom Skript erfunden, sondern aus der Graph-Antwort übernommen. Beschreibung und `multiTenantApplicationsToProvision` bestehender Templates werden unverändert zurückgesendet.

### Anmeldung und Berechtigung

- **Delegierte Anmeldung** im Governance Tenant über `Connect-MgGraph` (Tenant aus `-TenantFqdn`). Das Skript nutzt keine App-Registrierung, kein Secret und kein Zertifikat.
- **Berechtigung**: `TenantGovernance-PolicyTemplate.ReadWrite.All` (delegiert, Lesen und Schreiben der Templates). Welche Entra-Rolle das anmeldende Konto zusätzlich benötigt, wurde nicht ermittelt.
- **Sitzung**: Der Anmeldekontext gilt nur für den PowerShell-Prozess (`ContextScope Process`). Das Skript meldet sich am Ende nicht ab.
- **Sitzungswiederverwendung**: Eine vorhandene Graph-Sitzung wird wiederverwendet, wenn Tenant, Anmeldeart (delegiert) und die genannte Berechtigung passen; andernfalls erfolgt eine interaktive Anmeldung. Für den Tenant-Vergleich wird die Tenant-ID zum FQDN über den öffentlichen Metadatenendpunkt von `login.microsoftonline.com` ermittelt (OpenID-Konfiguration, ohne Anmeldung, kein Microsoft-Graph-Aufruf). Schlägt dieser Abruf fehl, etwa bei einem blockierten Endpunkt, wird die Sitzung nicht wiederverwendet.
- **`-NonInteractive`**: verhindert die interaktive Anmeldung. Ohne passende vorhandene Sitzung bricht das Skript mit einer Fehlermeldung ab, bevor Templates gelesen oder geändert werden. Der Schalter ersetzt keine unbeaufsichtigte Authentifizierung; eine solche ist nicht implementiert.

### Validierung, Wiederholung und Protokollierung

- **Prüfung vor Schreibzugriffen**: Das Skript bricht ohne Änderung ab, wenn die CurrentDeployment-Datei keine Rolle enthält, `eamTierLevelTagValue` fehlt oder keine Zahl ist, `roleTemplateId` oder `roleAssignableSecurityGroupObjectId` fehlen oder eine `roleTemplateId` mehrfach vorkommt. Diese Prüfung läuft vollständig vor dem ersten Schreibzugriff auf Graph. Würde ein Template mehr als zehn Rollen enthalten, bricht das Skript mit einer Meldung ab; diese Prüfung läuft je Tier unmittelbar vor dessen Schreibzugriffen, Änderungen vorheriger Tiers bleiben bestehen.
- **Wiederholung**: Bei Drosselung (HTTP 429) und bei der Fehlermeldung `Group <id> does not exist` (HTTP 400; frisch angelegte Gruppen sind dem Governance-Dienst anfangs noch unbekannt) wiederholt das Skript die Anfrage. Es gibt höchstens sieben Versuche mit Wartezeiten von 4, 8, 16 und danach 30 Sekunden; erkannt wird am Fehlertext. Ein `Retry-After`-Header wird derzeit **nicht** ausgewertet. Andere Fehler werden sofort weitergegeben.
- **`-WhatIf`**: Anmeldung (falls nötig), Lesen der Templates, Eingabeprüfung und Planung laufen wie gewohnt. Für jede geplante Änderung erscheint eine WhatIf-Meldung (`Template erstellen`, `Template aktualisieren`, `Zuweisungen leeren`); es erfolgen keine POST- oder PATCH-Aufrufe und es werden keine Template-Dateien geschrieben. Die Zusammenfassung nennt die Zahl der nur geplanten Änderungen.
- **`-LogPath`**: Ohne Angabe erfolgt nur die Konsolenausgabe. Mit `-LogPath` schreibt das Skript zusätzlich in eine UTF-8-Logdatei, an die angehängt wird. Das Verzeichnis muss existieren, sonst bricht das Skript ab. Jede Zeile hat die Form `[UTC-Zeitstempel] [INFO|WARN] Meldung`. Die Logdatei enthält Template-Namen und Dateipfade, keine Tokens oder Geheimnisse, und wird auch bei `-WhatIf` geschrieben.

### Ausgaben

- **Konsole**: Meldungen je Template und eine Zusammenfassung, z. B. `Abgleich abgeschlossen: 0 erstellt, 1 aktualisiert, 0 geleert, 3 unverändert.`
- **Lokale JSON-Dateien**: Für jedes erstellte, aktualisierte oder geleerte Template schreibt das Skript die Graph-Antwort als `<TemplateDirectory>\<Templatename>.json` (UTF-8 ohne BOM; die Zeichen `\ / : * ? " < > |` im Namen werden durch `_` ersetzt). Die Dateien sind Kopien zur Nachvollziehbarkeit und keine Eingabe des Skripts. Unveränderte Templates werden nicht neu geschrieben. Dateien gleichen Namens werden überschrieben, unter Windows in der Regel ohne Unterscheidung der Groß- und Kleinschreibung. Das Schreiben erfolgt atomar über eine Temp-Datei; kurze Dateisperren werden mit bis zu fünf Versuchen abgefangen. Schlägt das Schreiben einer Datei dennoch fehl, ist die Graph-Änderung bereits erfolgt: Das Skript verarbeitet die übrigen Templates weiter und meldet die Dateifehler am Ende als Fehler.
- Die JSON-Dateien enthalten Template-Namen, Object IDs der Gruppen und Graph-Metadaten (`id`, `version`, Zeitstempel).

### Umsetzungsstand

Die beschriebene Funktionsweise ist im Skript umgesetzt. Geprüft wurde sie wie folgt:

- **Offline**: PowerShell-Parser und ein lokaler Testharness mit simuliertem Microsoft Graph (136 Prüfungen; nicht Teil des Repositorys). Abgedeckt sind u. a. Abgleich, stabile Zuordnung, First-Fit, Zehnergrenze, Leeren und Wiederverwenden, Signaturvergleich, Paging, Eingabeprüfung, `-WhatIf`, Altnamen und das Schreiben der Dateien.
- **Live in einem Demo-Tenant** (Läufe am 12. und 13.11.2026): Erstanlage mit 30 Rollen (vier Templates), Wiederholung ohne Änderung, `-WhatIf`, Entfernen und Hinzufügen einer Rolle, Auffüllen freier Plätze, Leeren und Wiederverwenden eines Templates, Entfall eines Tiers, Tier-Wechsel einer Rolle, Austausch einer Gruppe, elfte Rolle eines Tiers, Unberührtheit fremder Templates und des Default-Templates, Wiederholung bei noch nicht replizierter Gruppe und Sitzungswiederverwendung.
- Weitere Tenants, insbesondere der produktive Governance Tenant, wurden nicht getestet.

### Grenzen

- **Beta-API**: Das Skript nutzt den Microsoft-Graph-**beta**-Endpunkt `https://graph.microsoft.com/beta/directory/tenantGovernance/governancePolicyTemplates`. Laut [Microsoft-Dokumentation](https://learn.microsoft.com/en-us/graph/versioning-and-support) sind im beta-Endpunkt Breaking Changes und Deprecations zu erwarten, und die Nutzung von beta-APIs in Produktivanwendungen wird nicht unterstützt. Die beta-Antworten enthielten die Header `deprecation` (3. September 2026) und `sunset` (3. September 2028). In Tests in einem Demo-Tenant schlug das Anlegen eines Templates (flacher Body ohne Zuweisungen) gegen v1.0 mit `The governancePolicyTemplateOdata field is required.` fehl, derselbe Aufruf gegen beta war erfolgreich. Die Ursache wurde nicht untersucht; v1.0 wurde seither nicht erneut getestet.
- **Obergrenze von zehn Rollen je Template**: Vorgabe dieser Lösung (konservativ, gezählt werden Rollen statt Zuweisungen). Sie ist kein nachgewiesenes Limit der Microsoft-Plattform und wurde nicht gegen die Plattform getestet.
- **Wiederholung**: `Retry-After` wird nicht ausgewertet; die Wartezeiten sind fest.
- **Anmeldung**: nur delegiert und interaktiv; `-NonInteractive` ersetzt keine unbeaufsichtigte Authentifizierung.
- **Kein Löschen**: Templates werden nie gelöscht, sondern geleert und wiederverwendet. Ein Löschen nicht mehr benötigter Templates ist nicht umgesetzt.
- **Kein Rollback**: Bricht ein Lauf nach einzelnen Änderungen ab, bleiben diese bestehen; ein erneuter Lauf gleicht den Rest ab.

### Offene Arbeiten

- **Live-Tests**: `-NonInteractive` und die Behandlung von HTTP 429 wurden nicht live getestet. Ein Test im produktiven Governance Tenant steht aus.
- **Anwendungen in Templates**: Das Skript sendet vorhandene Anwendungen (`multiTenantApplicationsToProvision`) beim Aktualisieren unverändert zurück. Ob Graph dabei enthaltene schreibgeschützte Felder akzeptiert, ist nicht getestet (betrifft z. B. das Template `Bnk-Tier0-Global`); die Alternative, nur die Zuweisungen zu patchen, ebenfalls nicht.
- **Erster Lauf in einem Tenant mit bestehenden Templates**: Die Änderungen vorher mit `-WhatIf` prüfen. Templates mit Altnamen werden mitverwaltet und ihre Zuweisungen an das Current Deployment angepasst; ob Altnamen übernommen oder migriert werden, ist zu klären.
- **`-TenantGroup`**: Der Wert wird nicht gegen den Namen der CurrentDeployment-Datei geprüft; eine falsche Kombination ist möglich.
- **`Retry-After`** auswerten.
- **Obergrenze von zehn Rollen** gegen die Plattform prüfen.
- **Beta-Abhängigkeit** vor einer produktiven Nutzung bewerten (Deprecation und Sunset; erneuter Test gegen v1.0).
- **Berechtigungen**: erforderliche Entra-Rolle des anmeldenden Kontos ermitteln und dokumentieren.
- **Governance Relationships und Handshakes** sind nicht Teil des Skripts (siehe Abschnitt Handshakes).

## Handshakes

Governance Handshakes werden auf Basis der Konfiguration in JSON erstellt. Die Konfiguration ist der Single-Point-Of-Truth, welche Governance Beziehungen bestehen. 

**Stand:** Die Handshake-Automatisierung ist implementiert, Phase 2 aber nur offline geprüft: `governanceRelationships\Invoke-GovernanceRelationship.ps1` setzt Phase 1 um (der Member sendet die Einladung, der Master bestätigt sie; siehe `governanceRelationships\README.md`). Mit `-ConfigurationPath` folgt Phase 2: Das Skript liest die Templates je Tenant-Gruppe aus dem Master, gleicht sie mit den Beziehungen und offenen Requests des Members ab, legt für fehlende und veraltete Templates Requests im Master an, nimmt sie im Member an und prüft die Beziehungen (siehe `governanceRelationships\README.md`, Abschnitte Template-Ermittlung und Abgleich, Request und Annahme). Verwaiste und leere Beziehungen werden gemeldet und nur nach einem ausdrücklichen Ja je Beziehung am Ende des Laufs beendet (siehe `governanceRelationships\README.md`, Abschnitt Beenden verwaister und leerer Beziehungen). `New-GovernancePolicyTemplate.ps1` legt keine Beziehungen an und ändert oder löscht keine. Das folgende JSON ist ein Entwurf und entspricht nicht dem Format der vorhandenen Dateien unter `governanceRelationships\<Tenant>\governanceRelationships.json` (dort: `tenantGroupBank`, `tenantGroupInhouse` und `tenantGroupResource`, ohne Statusfelder). Der Umgang mit Beziehungen, die nicht im JSON erfasst sind, ist nicht festgelegt.

```json
{
    "iamStage": "Entwicklung",
    "governanceTenantPrimaryDomain": "",
    "governanceTenantId": "",
    "governedTenants": [
        {
            "tenantPrimaryDomain": "",
            "tenantId": "",
            "handshakeStatusGovernanceTenant": "",
            "handshakeStatusTenant":""

        },
        {
            "tenantPrimaryDomain": "",
            "tenantId": "",
            "handshakeStatusGovernanceTenant": "",
            "handshakeStatusTenant":""
        }
    ]
}
```