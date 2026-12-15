## GDAP-Rollendefinition und Sicherheitsgruppen

Dieser Ordner ist die Vorstufe für die Governance Policy Templates und das IAM-Onboarding (ZIAM/OneIM). Aus einer von Hand gepflegten Rollendatei entstehen role-assignable Sicherheitsgruppen im Governance Tenant und eine Datei mit deren Object IDs (`CurrentDeployment`). Aus dieser Datei erzeugt das Template-Skript die Governance Policy Templates, die der Handshake an die Member-Tenants sendet.

Alle Befehle laufen in `pwsh` und gehen vom Repository-Root aus.

## Inhalt

- [Reihenfolge auf einen Blick](#reihenfolge-auf-einen-blick)
- [Einmal festlegen](#einmal-festlegen)
- [Schritt 1: Rollen eintragen](#schritt-1-rollen-eintragen)
- [Schritt 2: Klassifizieren](#schritt-2-klassifizieren)
- [Schritt 3: Gruppen bereitstellen](#schritt-3-gruppen-bereitstellen)
- [Schritt 4: CurrentDeployment prüfen](#schritt-4-currentdeployment-prüfen)
- [Schritt 5: Templates abgleichen](#schritt-5-templates-abgleichen)
- [Schritt 6: Handshake](#schritt-6-handshake)
- [Neue Rolle hinzufügen](#neue-rolle-hinzufügen)
- [Rolle entfernen oder ändern](#rolle-entfernen-oder-ändern)
- [Dateien](#dateien)
- [Fehlersuche](#fehlersuche)
- [Sicherheit](#sicherheit)
- [Getestet und nicht getestet](#getestet-und-nicht-getestet)

## Reihenfolge auf einen Blick

| Schritt | Aktion | Skript | Ändert einen Tenant? |
| --- | --- | --- | --- |
| 1 | Rollen von Hand in die Rollendatei eintragen (drei Felder) | Editor | Nein |
| 2 | Tier-Klassifizierung ergänzen | `gdap\Get-GdapRoleTierClassification.ps1` | Nein, nur lokale Datei (lädt EntraOps von GitHub) |
| 3 | Sicherheitsgruppen anlegen, `CurrentDeployment` schreiben | `gdap\Deploy-GdapPimGroups.ps1` | **Ja**: legt Gruppen im Governance Tenant an |
| 4 | `CurrentDeployment` prüfen | Konsole | Nein |
| 5 | Templates erstellen oder aktualisieren | `governanceTemplates\New-GovernancePolicyTemplate.ps1` | **Ja**: Templates im Governance Tenant |
| 6 | Beziehungen zu den Membern herstellen oder erneuern | `governanceRelationships\Start-GovernanceToolkit.ps1` über die Menüpunkte `[1]` (Member onboarden, Herstellen), `[4]` (Beziehungen vergleichen) und `[5]` (Beziehungen aktualisieren, Erneuern) | **Ja**: Governance Tenant und Member |

Die IAM-Skripte unter `iam\` verwenden dieselbe `CurrentDeployment`-Datei rein lokal für ZIAM/OneIM (siehe [iam/README.md](../iam/README.md)).

## Einmal festlegen

Die folgenden Zeilen ersetzen alle Platzhalter in den Schritten. Wert und Pfade genau einmal anpassen und in derselben `pwsh`-Sitzung bleiben.

```powershell
$tenantFqdn  = '<tenant>.onmicrosoft.com'   # Governance Tenant (Master)
$tenantGroup = 'Bnk'                        # Bnk, Atr oder Rss

$roleFile    = ".\gdap\$tenantFqdn\$($tenantGroup)_gdap_pimRoleAssignments.json"
$currentFile = ".\gdap\$tenantFqdn\current\CurrentDeployment_$($tenantGroup)_gdap_pimRoleAssignments.json"
$templateDir = ".\governanceTemplates\$tenantFqdn"
```

Der Dateiname der Rollendatei muss nicht dem Muster folgen, er muss nur zu `$roleFile` passen. Heißt die Datei anders (zum Beispiel `Demo_gdap_pimRoleAssignments.json`), `$roleFile` und `$currentFile` entsprechend setzen.

| Gruppe | Präfix | Template-Namen |
| --- | --- | --- |
| `tenantGroupBank` | `Bnk` | `Bnk-Tier0-01`, `Bnk-Tier1-01` |
| `tenantGroupInhouse` | `Atr` | `Atr-Tier0-01` |
| `tenantGroupResource` | `Rss` | `Rss-Tier0-01` |

Die Ordner `gdap\<tenant>\current` und `governanceTemplates\<tenant>` müssen vor Schritt 3 und 5 existieren. Einmalig anlegen:

```powershell
New-Item -ItemType Directory -Path ".\gdap\$tenantFqdn\current" -Force | Out-Null
New-Item -ItemType Directory -Path $templateDir -Force | Out-Null
```

## Schritt 1: Rollen eintragen

**Wo:** in `$roleFile`, ein JSON-Array. **Was:** je Rolle genau drei Felder. Alles andere erzeugt Schritt 2.

```json
[
  {
    "roleName": "<Anzeigename der Entra-Rolle>",
    "roleTemplateId": "<Template-ID der Rolle>",
    "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIE-<RolleOhneLeerzeichen>"
  }
]
```

| Feld | Eintragen |
| --- | --- |
| `roleName` | Anzeigename der eingebauten Entra-Rolle |
| `roleTemplateId` | Template-ID der Rolle. **Nicht abtippen**, sondern aus dem Entra Admin Center (Rollen und Administratoren, Seite „Beschreibung“ der Rolle) oder aus einer vorhandenen Datei kopieren. Ein überzähliges Zeichen reicht, damit Schritt 2 mit „At least one category must be provided.“ abbricht. |
| `roleAssignableSecurityGroupName` | Name der Gruppe nach dem Muster `GDAP-<TenantGroup>-<PIE\|PIM>-<Rolle>`. Die Skripte prüfen nur das Präfix `GDAP-Bnk-`, `GDAP-Atr-` oder `GDAP-Rss-`. |

**Nicht eintragen:** `eamTierLevelName`, `eamTierLevelTagValue`, `entraOpsCategories` und `primaryGovernanceCategory`. Sie kommen aus Schritt 2. Werte aus einem anderen Eintrag zu kopieren setzt das falsche Tier und damit das falsche Template.

> **Achtung: Die Datei muss alle Rollen der Gruppe enthalten.** `Deploy-GdapPimGroups.ps1` schreibt `CurrentDeployment` genau aus dieser Datei. Enthält sie weniger Rollen als der bisherige Stand, schrumpft `CurrentDeployment`, das Template-Skript leert die übrigen Rollen aus den Templates, und der nächste Handshake nimmt sie den Membern. Vor dem Lauf die Rollenzahl von Rollendatei und bisheriger `CurrentDeployment` vergleichen.

**Prüfen** (zeigt jede Rolle, deren ID kein gültiges GUID-Format hat; leere Ausgabe ist gut):

```powershell
Get-Content -LiteralPath $roleFile -Raw | ConvertFrom-Json |
    Where-Object { $_.roleTemplateId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' } |
    Select-Object roleName, roleTemplateId
```

Jede `roleTemplateId` darf nur einmal vorkommen. Jeder Eintrag braucht `roleAssignableSecurityGroupName`, nicht `securityGroupName` (altes Schema, siehe [Fehlersuche](#fehlersuche)).

## Schritt 2: Klassifizieren

Ergänzt Tier und Kategorie je Rolle aus dem öffentlichen EntraOps-Katalog. Das Skript braucht Zugriff auf `raw.githubusercontent.com` und keinen Tenant. Es kennt kein `-WhatIf`.

```powershell
$classifyParams = @{
    json       = $roleFile
    OutputFile = $roleFile
}
.\gdap\Get-GdapRoleTierClassification.ps1 @classifyParams
```

- **Erwartet:** je Rolle ein Objekt in der Konsole, ohne rote Fehler. `eamTierLevelTagValue` ist `0` (ControlPlane) oder `1` (ManagementPlane), `roleAssignableSecurityGroupName` ist gefüllt.
- **Überschreiben ist möglich**, weil das Skript die Eingabe vollständig liest, bevor es schreibt. Es gibt aber keine Sicherung: Datei vorher committen oder kopieren, oder eine zweite Datei als `-OutputFile` verwenden.
- **Nicht auf eine `CurrentDeployment`-Datei anwenden.** Das Skript behält nur zehn Felder und verliert `roleAssignableSecurityGroupObjectId`.
- **Eine Rolle:** `ConvertTo-Json` schreibt dann ein Objekt statt eines Arrays. `Deploy-GdapPimGroups.ps1` verarbeitet beides.

## Schritt 3: Gruppen bereitstellen

Legt für jede Rolle die role-assignable Sicherheitsgruppe im Governance Tenant an oder übernimmt eine vorhandene gleichnamige Gruppe, und schreibt `$currentFile`.

```powershell
$deployParams = @{
    TenantFqdn               = $tenantFqdn
    GdapPimRoleConfiguration = $roleFile
    OutputPath               = $currentFile
}
```

Zuerst die Vorschau. Sie meldet sich an und liest Gruppen, legt aber nichts an und schreibt keine Datei:

```powershell
.\gdap\Deploy-GdapPimGroups.ps1 @deployParams -WhatIf
```

Dann der echte Lauf:

```powershell
.\gdap\Deploy-GdapPimGroups.ps1 @deployParams
```

- **Erwartet:** je vorhandener Gruppe `Using existing group '<Name>' (<Id>)`, bei einer neuen Gruppe nur die Zeile `Processing target '<Name>'.`; am Ende `Saved deployment configuration to '...'`.
- **Pfadregel:** `-GdapPimRoleConfiguration` und `-OutputPath` müssen verschiedene Dateien sein, und `gdap\<tenant>\current` muss existieren.
- **Bestehende Gruppe:** wird nur übernommen, wenn sie eine nicht mailaktivierte Sicherheitsgruppe mit zugewiesener Mitgliedschaft und `isAssignableToRole = true` ist und in keiner Restricted Administrative Unit liegt. Sonst bricht das Skript ab.
- **Berechtigung:** delegiert, Scope `Group.ReadWrite.All`. Das Anlegen role-assignable Gruppen verlangt in Entra zusätzlich eine passende Rolle des Kontos; welche, prüft das Skript nicht.
- **Abbruch mittendrin:** schon angelegte Gruppen bleiben, `CurrentDeployment` wird nicht geschrieben. Ein erneuter Lauf macht weiter.

## Schritt 4: CurrentDeployment prüfen

```powershell
Get-Content -LiteralPath $currentFile -Raw | ConvertFrom-Json |
    Format-Table roleName, eamTierLevelTagValue, roleAssignableSecurityGroupObjectId
```

Jede Zeile braucht ein numerisches `eamTierLevelTagValue` und eine GUID in `roleAssignableSecurityGroupObjectId`, und die Zeilenzahl muss der Zahl der Rollen entsprechen. Ein leeres Feld heißt: Schritt 2 oder der echte Lauf von Schritt 3 fehlt.

## Schritt 5: Templates abgleichen

Das Skript gruppiert die Rollen nach Tier und legt je höchstens zehn Rollen ein Template `<TenantGroup>-Tier<n>-<nn>` an, aktualisiert oder leert es. Details: [governanceTemplates/README.md](../governanceTemplates/README.md).

```powershell
$templateParams = @{
    TenantFqdn            = $tenantFqdn
    CurrentDeploymentPath = $currentFile
    TemplateDirectory     = $templateDir
    TenantGroup           = $tenantGroup
}
```

Vorschau:

```powershell
.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @templateParams -WhatIf
```

Echter Lauf:

```powershell
.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @templateParams
```

- **Rolle vorher aktivieren.** Dieses Skript aktiviert keine Rolle. Im Entra Admin Center die Rolle Tenant Governance Administrator im Governance Tenant aktivieren, **danach ein neues `pwsh` öffnen** und erst dann das Skript starten. Ein Token, das vor der Aktivierung ausgestellt wurde, enthält die Rolle nicht.
- **Anmeldung.** Scope `TenantGovernance-PolicyTemplate.ReadWrite.All`. Passt eine vorhandene Sitzung nicht, meldet das Skript neu an.
- **`-TenantGroup` muss zur Datei passen.** Das Skript prüft den Dateinamen nicht gegen den Parameter. Der Standardwert ist `Bnk`.
- **Erwartet:** je Template `Erstelle Template:` oder `Aktualisiere Template:` und am Ende `Abgleich abgeschlossen: ...`. Ein sofort wiederholter Lauf meldet nur `unverändert`.
- **Andere Templates** (zum Beispiel `Demo-...`) und `Default` bleiben unberührt und erscheinen als „Nicht verwaltet“.
- Ein geändertes Template erhöht seine Version. Das ist das Signal für den Handshake (Schritt 6), eine Beziehung zu erneuern.

## Schritt 6: Handshake
Der Handshake sendet je Template einen Request an jeden Member der Tenant-Gruppe, der Member nimmt ihn an. Er braucht die Konfigurationsdatei mit den Membern, die Engine und PowerShell 7.6. Anleitung: [governanceRelationships/README.md](../governanceRelationships/README.md).

Im Alltag läuft Schritt 6 über das Menü: `[1]` onboardet noch nicht verwaltete Member, `[4]` vergleicht den Soll- und Istzustand und `[5]` erneuert fehlende und veraltete Beziehungen. Der folgende direkte Aufruf ist der breite End-to-End-Ablauf, der Onboarding und Erneuerung in einem Lauf zusammenfasst; er ist bewusst kein Menüpunkt.

```powershell
$params = @{
    GoverningTenantFqdn = $tenantFqdn
    ConfigurationPath   = ".\governanceRelationships\$tenantFqdn\governanceRelationships.json"
}
.\governanceRelationships\Invoke-GovernanceRelationship.ps1 @params
```
- **Rolle:** Das Skript wählt und aktiviert die Rolle selbst. Jede Aktivierung und jede erlaubte Erneuerung fordert unverändert genau 120 Minuten (`PT2H`) an, den Atruvia-Standard; eine Dauer ist nicht anzugeben. `RoleActivationDurationMinutes = 120` bleibt als veralteter Kompatibilitätsparameter erhalten und akzeptiert ausschließlich 120.
- **Ergebnis:** Neue Templates sind für den Member **Missing**, geänderte **Stale**; beide erhalten einen Request. Der Member bestätigt jede Annahme einzeln.
- **Wirkung:** Eine Änderung der Templates wirkt beim Member erst, wenn er den Request angenommen hat.

## Neue Rolle hinzufügen

1. Eintrag mit den drei Feldern in `$roleFile` anhängen (Schritt 1, ID kopieren, nicht tippen).
2. ID-Prüfung aus Schritt 1 ausführen.
3. Schritt 2: `Get-GdapRoleTierClassification.ps1`. Die Rolle muss ein Tier erhalten haben.
4. Schritt 3: `Deploy-GdapPimGroups.ps1`, zuerst mit `-WhatIf`. Nur die neue Gruppe wird angelegt, bestehende werden übernommen.
5. Schritt 4: Rollenzahl und Object ID prüfen.
6. Rolle im Governance Tenant aktivieren, neues `pwsh`, dann Schritt 5 mit `-WhatIf` und echt.
7. Schritt 6: Handshake. Das geänderte Template ist Stale, der Request erneuert die Beziehung.

Eine Rolle mit Tier `0` landet in `<TenantGroup>-Tier0-<nn>` (erstes Template mit weniger als zehn Rollen), eine mit Tier `1` in `<TenantGroup>-Tier1-<nn>`. Ist ein Template voll, entsteht das nächste.

## Rolle entfernen oder ändern

- **Entfernen:** Eintrag aus `$roleFile` löschen, dann die Schritte 2 bis 5, danach der Handshake. Die Rolle verschwindet aus `CurrentDeployment` und aus ihrem Template; das Template erhält eine neue Version, und der Handshake erneuert die Beziehung mit dem neuen Stand.
- **Gruppe bleibt:** Die Sicherheitsgruppe im Tenant wird **nicht** gelöscht. Ein leeres Template wird ebenfalls nicht gelöscht, sondern geleert und später wiederverwendet.
- **Wirkung beim Member:** erst nach dem Handshake und der Annahme des neuen Requests. Eine Rolle, die mehrere Beziehungen tragen, bleibt beim Member bestehen, solange eine andere Beziehung sie trägt.
- **Gruppenname ändern:** `Deploy-GdapPimGroups.ps1` benennt nicht um, sondern legt eine neue Gruppe an. Die alte bleibt bestehen.
- **Tier ändern:** die Rolle wechselt in ein Template des neuen Tiers.

## Dateien

| Datei | Erzeugt durch | In Git? |
| --- | --- | --- |
| `gdap\<tenant>\<TenantGroup>_gdap_pimRoleAssignments.json` | von Hand, danach Schritt 2 | Atruvia-Tenant-Ordner: ja |
| `gdap\<tenant>\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` | nur `Deploy-GdapPimGroups.ps1` | Atruvia-Tenant-Ordner: ja |
| `governanceTemplates\<tenant>\<Template>.json` | `New-GovernancePolicyTemplate.ps1` (Kopie der Graph-Antwort) | nein |
| Lab-, Demo- und Testordner mit eigenen Tenant-Namen | von Hand oder Testläufe | **nie** |

| Feld | Quelle | Bedeutung |
| --- | --- | --- |
| `roleName`, `roleTemplateId`, `roleAssignableSecurityGroupName` | von Hand | die drei Eingabefelder |
| `eamTierLevelTagValue` | Schritt 2 | `0` oder `1`, einziges Kriterium für die Template-Aufteilung |
| `eamTierLevelName`, `entraOpsCategories`, `primaryGovernanceCategory` | Schritt 2 | informativ |
| `activeAssignmentSecurityGroupName`, `eligibleAssignmentSecurityGroupName`, `restrictedAdminUnitDisplayName` | Schritt 2 | von keinem Folgeskript gelesen (`Eligble` ist die Schreibweise im Skript) |
| `roleAssignableSecurityGroupObjectId` | Schritt 3 | Object ID der Gruppe, Pflicht für Schritt 5 |

## Fehlersuche

| Meldung | Ursache | Maßnahme |
| --- | --- | --- |
| Pfad-Validierung: Datei nicht gefunden | Ein Platzhalter wie `<TenantGroup>` steht noch im Pfad, oder die Datei heißt anders. | Variablen aus [Einmal festlegen](#einmal-festlegen) setzen und den echten Dateinamen prüfen. |
| `Each configuration entry requires a nonempty string property 'roleAssignableSecurityGroupName'` | Die Datei nutzt das alte Feld `securityGroupName`. | Feld umbenennen. Alte Dateien, zum Beispiel die Atr-Datei im Atruvia-Ordner, sind nicht migriert und werden von den aktuellen Skripten nicht verarbeitet. |
| `At least one category must be provided.` | Die `roleTemplateId` ist im EntraOps-Katalog nicht vorhanden, meist ein Tippfehler. | ID kopieren, GUID-Prüfung aus Schritt 1 ausführen. |
| Viele Fehler `Sie können keinen Methodenaufruf für einen Ausdruck mit Nullwert ausführen` in Schritt 2 | `roleAssignableSecurityGroupName` fehlt, das Skript schreibt trotzdem eine unvollständige Ausgabe. | Ausgabedatei verwerfen, Feld ergänzen, erneut starten. |
| `Input and output paths must be different.` | Eingabe und Ausgabe von Schritt 3 sind dieselbe Datei. | `$currentFile` als `-OutputPath` verwenden. |
| `Output directory '...' does not exist.` | `current` oder das Template-Verzeichnis fehlt. | Ordner anlegen ([Einmal festlegen](#einmal-festlegen)). |
| Gruppe „incompatible“, „must be a non-mail-enabled security group“ oder „Multiple groups have displayName“ | Im Tenant besteht schon eine gleichnamige Gruppe mit anderen Eigenschaften. | Gruppe bereinigen oder einen neuen Namen vergeben. |
| `<Rolle>: roleAssignableSecurityGroupObjectId fehlt` in Schritt 5 | Schritt 3 lief nur mit `-WhatIf`, oder die falsche Datei wurde übergeben. | Schritt 3 echt ausführen, `$currentFile` übergeben. |
| `Group <id> does not exist` in Schritt 5 | Eine neue Gruppe ist dem Governance-Dienst noch nicht bekannt. | Kurz warten, Schritt 5 wiederholen, denselben `-TenantFqdn` verwenden. |
| `InvalidRoleAssignmentRequestSchedule` in Schritt 6 | Die PIM-Richtlinie des Tenants lehnt die geforderten zwei Stunden ab. | Richtlinie im betroffenen Tenant prüfen; das Toolkit fordert unverändert genau 120 Minuten (`PT2H`) an und probiert keine andere Dauer. |

## Sicherheit

- Schritt 3 legt Gruppen an, Schritt 5 ändert Templates, Schritt 6 ändert Beziehungen. Jeder dieser Schritte zuerst mit `-WhatIf` (Schritt 6: `-WhatIf` liest nur und aktiviert keine Rolle).
- Die Mitgliedschaft der Gruppen `GDAP-...` verleiht nach dem Handshake delegierte Administratorrechte in den Member-Tenants. Mitglieder nur über den vorgesehenen ZIAM- und PIM-Prozess vergeben.
- **Nie committen:** Lab-, Demo- und Testordner mit eigenen Tenant-Namen, Dateien mit Tenant- oder Object-IDs außerhalb der Atruvia-Ordner, Logdateien, Tokens und Geheimnisse. Die `.gitignore` schließt nur `tmp/` und `todo.md` aus. Vor jedem Commit `git status --short` prüfen. Bereits versionierte Dateien bleiben es, auch wenn ein Ausschluss eingetragen wird.
- Tokens liegen nur im Prozess. Privilegierte Rollen nur so lange aktivieren, wie der Lauf dauert.

## Getestet und nicht getestet

**Live getestet** (Lab: ein Governance Tenant, ein Member, Gruppe Bank):

- Schritte 2 bis 6 nacheinander mit mehreren Rollen und zwei Tiers: Tier 0 und Tier 1 ergeben zwei Templates, der Handshake legt je Template einen Request an, der Member nimmt ihn an, die Beziehungen sind aktiv.
- Rolle hinzufügen: neue Gruppe angelegt, Template erhält die Rolle, der Handshake erneuert die Beziehung.
- Rolle entfernen: Template erhält eine neue Version, der Handshake erneuert die Beziehung auf den neuen Stand.
- Eingabefehler: überzähliges Zeichen in der `roleTemplateId` und Datei im alten Schema brechen mit den oben genannten Meldungen ab, ohne etwas im Tenant zu ändern.
- Aktivierung der Rolle mit `RoleActivationDurationMinutes = 120`.

**Nicht geprüft:**

- **Atruvia-Bestand:** Die Datei `Atr_gdap_pimRoleAssignments.json` im Atruvia-Ordner (36 Rollen) nutzt `securityGroupName`. `Bnk_gdap_pimRoleAssignments.json` enthält eine Rolle, die zugehörige `CurrentDeployment` dagegen 30. Ein Deploy-Lauf mit der Bnk-Datei würde `CurrentDeployment` auf eine Rolle verkleinern. Beides ist mit Lennart zu klären.
- **Bedeutung von `PIE` und `PIM`** im Gruppennamen ist aus dem Code nicht ableitbar.
- **Mindestrolle und Einwilligung:** Welche Entra-Rolle das Konto für Schritt 3 und 5 braucht und wie die Einwilligung für `Group.ReadWrite.All` und `TenantGovernance-PolicyTemplate.ReadWrite.All` bereitgestellt wird, prüft kein Skript.
- **Lizenzen** (zum Beispiel Entra ID P2 oder Governance) werden nicht geprüft.
- **EntraOps-Abhängigkeit:** Schritt 2 lädt zur Laufzeit vom `main`-Branch. Proxy-Freigabe, Schemaänderungen und neue Rollen ohne Katalogeintrag sind nicht abgesichert.
- **Zehn Rollen je Template** ist eine Vorgabe der Lösung, kein bestätigtes Plattformlimit. Das Template-Skript nutzt den Beta-Endpunkt.
- **Rückbau:** Für entfernte oder umbenannte Rollen gibt es kein Skript, das die Gruppe in Entra oder ZIAM löscht.
- Mehrere Gruppen (`Atr`, `Rss`), mehr als zehn Rollen je Tier und mehrere Member in einem Lauf.
