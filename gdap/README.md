# GDAP-Rollendefinition und Sicherheitsgruppen

Dieser Ordner bildet die Vorstufe für Governance Policy Templates und das IAM-Onboarding (ZIAM/OneIM). Alle Pfadangaben und Befehle in dieser Anleitung gehen vom Repository-Root aus.

## Inhalt

- [Zweck und Überblick](#zweck-und-überblick)
- [Ablauf in einem Bild](#ablauf-in-einem-bild)
- [Dateien](#dateien)
- [Voraussetzungen](#voraussetzungen)
- [Schritt für Schritt](#schritt-für-schritt)
- [Neue Rolle hinzufügen](#neue-rolle-hinzufügen)
- [Rolle entfernen oder ändern](#rolle-entfernen-oder-ändern)
- [Wiederholbarkeit und Fehlerbehandlung](#wiederholbarkeit-und-fehlerbehandlung)
- [Fehlersuche](#fehlersuche)
- [Sicherheit](#sicherheit)
- [Nicht geprüft und offene Punkte](#nicht-geprüft-und-offene-punkte)

## Zweck und Überblick

Der Ordner `gdap` verwaltet pro Governance Tenant (`<tenant>.onmicrosoft.com`) und Tenant-Gruppe (`<TenantGroup>`: `Bnk`, `Atr` oder `Rss`) die delegierten Microsoft-Entra-Verzeichnisrollen, die der Governance Tenant später in verwalteten Tenants wahrnehmen soll. Aus einer manuell gepflegten Rollendatei ergänzt `Get-GdapRoleTierClassification.ps1` zunächst lokal die EAM-Tier-Klassifizierung aus dem öffentlichen EntraOps-Projekt; anschließend legt `Deploy-GdapPimGroups.ps1` für jede Rolle die zugehörige role-assignable Sicherheitsgruppe im Governance Tenant an (oder verwendet eine kompatible bestehende Gruppe wieder) und schreibt deren Microsoft-Entra-Object-IDs in eine `CurrentDeployment`-Datei unter `current\`. Erst diese `CurrentDeployment`-Datei enthält alle Pflichtfelder, mit denen `governanceTemplates\New-GovernancePolicyTemplate.ps1` die Governance Policy Templates im Governance Tenant abgleicht und die Skripte unter `iam\` die Importdaten für ZIAM/OneIM erzeugen.

## Ablauf in einem Bild

Die Schrittnummern `03.01` bis `05` entsprechen der Gesamtübersicht in der [Root-README](../README.md).

```text
  [Manuell gepflegt, lokal]
  gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json
  (Pflichteingabe je Rolle: roleName, roleTemplateId, roleAssignableSecurityGroupName)
         |
         |  Schritt 03.01: .\gdap\Get-GdapRoleTierClassification.ps1
         |  [NUR LOKAL - kein Tenant-Zugriff; HTTPS-GET auf EntraOps/GitHub]
         v
  gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json
  (angereichert um eamTierLevelTagValue, eamTierLevelName, Kategorien, Legacy-Felder;
   weiterhin OHNE roleAssignableSecurityGroupObjectId)
         |
         |  Schritt 03.02: .\gdap\Deploy-GdapPimGroups.ps1
         |  [TENANT-ÄNDERUNG im Governance Tenant via Microsoft Graph v1.0:
         |   GET /groups, ggf. GET .../memberOf/administrativeUnit, POST /groups]
         v
  gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json
  (enthält zusätzlich roleAssignableSecurityGroupObjectId je Rolle)
         |
         +---------------------------------------------------------------+
         |                                                               |
         |  Schritt 04: .\governanceTemplates\New-GovernancePolicyTemplate.ps1
         |  [TENANT-ÄNDERUNG im Governance Tenant via Microsoft Graph beta:
         |   POST/PATCH governancePolicyTemplates + lokale JSON-Kopien]  |
         v                                                               |
  Governance Policy Templates (<TenantGroup>-Tier<n>-<nn>)               |  Schritt 03.03: .\iam\New-*.ps1
  und lokale Kopien unter governanceTemplates\<tenant>.onmicrosoft.com\  |  [NUR LOKAL - kein Graph-Aufruf:
         |                                                               |   JSON- und CSV-Erzeugung für ZIAM]
         |  Schritt 05: .\governanceRelationships\Invoke-GovernanceHandshake.ps1
         |  [TENANT-ÄNDERUNG in Governance Tenant und Member-Tenants]    v
         v                                                        iam\<tenant>.onmicrosoft.com\...
  Aktive Governance-Beziehungen (liest Templates nur aus Graph)   und ZIAM-Import-CSVs
```

| Phase | Skript | Ändert einen Tenant? | Netzwerkzugriffe |
| --- | --- | --- | --- |
| Rollen definieren | Manuell im Editor | Nein (nur lokale Datei) | Keine |
| Klassifizierung ergänzen (`03.01`) | `gdap\Get-GdapRoleTierClassification.ps1` | Nein (nur lokale Datei) | HTTPS-Abruf `raw.githubusercontent.com` (EntraOps) |
| Sicherheitsgruppen bereitstellen (`03.02`) | `gdap\Deploy-GdapPimGroups.ps1` | **Ja**, im Governance Tenant (unter `-WhatIf`: Anmeldung und Lesezugriffe, kein `POST`) | Microsoft Graph `v1.0` (`Group.ReadWrite.All`) |
| Templates abgleichen (`04`) | `governanceTemplates\New-GovernancePolicyTemplate.ps1` | **Ja**, im Governance Tenant (unter `-WhatIf`: Anmeldung und Lesezugriffe, kein `POST`/`PATCH`) | `login.microsoftonline.com` (OpenID-Metadaten) und Microsoft Graph `beta` (`TenantGovernance-PolicyTemplate.ReadWrite.All`) |
| IAM-Artefakte erzeugen (`03.03`) | `iam\New-GdapIamSecurityGroups.ps1` u. a. | Nein (nur lokale Dateien) | Keine |

## Dateien

### Dateitypen im Ordner `gdap`

| Dateityp / Pfadmuster | Wer erstellt / pflegt sie? | In Git committet? | Zweck |
| --- | --- | --- | --- |
| `gdap\Get-GdapRoleTierClassification.ps1` | Repository (Skript) | Ja | Liest die Rollendefinition, ergänzt die EntraOps-Tier-Klassifizierung und schreibt die 10 Standardfelder je Rolle. |
| `gdap\Deploy-GdapPimGroups.ps1` | Repository (Skript) | Ja | Prüft bzw. erstellt die role-assignable Sicherheitsgruppen im Governance Tenant und schreibt die `CurrentDeployment`-Datei. |
| `gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json` | Manuell angelegt, danach durch `Get-GdapRoleTierClassification.ps1` aktualisiert | **Ja**, für reguläre Atruvia-Tenant-Ordner | Fachlicher Soll-Zustand der GDAP-Rollen einer Tenant-Gruppe (`Bnk`, `Atr` oder `Rss`) ohne Tenant-spezifische Gruppen-Object-IDs. |
| `gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` | Ausschließliche Ausgabe von `Deploy-GdapPimGroups.ps1` | **Ja**, für reguläre Atruvia-Tenant-Ordner | Bestätigter Bereitstellungsstand im Governance Tenant inklusive `roleAssignableSecurityGroupObjectId`; Pflichteingabe für `governanceTemplates\` und `iam\`. |
| `gdap\<lab-tenant>.onmicrosoft.com\...` und `Demo_*_gdap_pimRoleAssignments.json` | Manuell bzw. durch Testläufe erzeugt | **Nein** (Lab-, Demo- und Testordner niemals committen; siehe [Sicherheit](#sicherheit)) | Lokale Test- und Evaluationsdaten außerhalb des produktiven Konfigurationsbestands. |

### Felder der JSON-Dateien

| Feld | Quelle | Pflicht in Eingabe / `CurrentDeployment` | Bedeutung und Verwendung im Code |
| --- | --- | --- | --- |
| `roleName` | Manuell | Ja (für Klassifizierung, Templates und IAM) | Anzeigename der eingebauten Microsoft-Entra-Verzeichnisrolle (z. B. `Security Administrator`). Geht in die Template-Signatur und ohne Leerzeichen in `Serviceinterne_Rolle` (`iam\`) ein. |
| `roleTemplateId` | Manuell | Ja (eindeutig je Datei) | Globale Template-GUID der Microsoft-Entra-Verzeichnisrolle. Schlüssel für den EntraOps-Abgleich (`roleId -eq roleTemplateId`) und für die stabile Zuordnung in `New-GovernancePolicyTemplate.ps1`. |
| `roleAssignableSecurityGroupName` | Manuell, durch `Deploy-GdapPimGroups.ps1` mit Graph-`displayName` bestätigt | Ja (nicht-leerer String) | Anzeigename der role-assignable Sicherheitsgruppe im Governance Tenant nach dem Muster `GDAP-<TenantGroup>-<PIE\|PIM>-<Rolle>`. `Get-GdapRoleTierClassification.ps1` liest über `.Split("-")[1]` das zweite Segment (`<TenantGroup>`); `Deploy-GdapPimGroups.ps1` prüft nur auf einen nicht-leeren String; `iam\New-IamTechnischeFunktionsrollen.ps1` verlangt exakt (case-sensitiv) das Präfix `GDAP-Bnk-`, `GDAP-Atr-` oder `GDAP-Rss-`. |
| `eamTierLevelTagValue` | `Get-GdapRoleTierClassification.ps1` | Ja in `CurrentDeployment` (`^\d+$`, z. B. `"0"` oder `"1"`) | Numerisches administratives Tier aus EntraOps (`0` = ControlPlane, `1` = ManagementPlane). Einziges Gruppierungskriterium für die Templates `<TenantGroup>-Tier<n>-<nn>`. |
| `eamTierLevelName` | `Get-GdapRoleTierClassification.ps1` | Nein (informativ) | Lesbarer EAM-Tier-Name aus EntraOps (z. B. `ControlPlane`, `ManagementPlane`). Wird von Folgeskripten nicht ausgewertet. |
| `entraOpsCategories` | `Get-GdapRoleTierClassification.ps1` | Nein (informativ) | Liste der EntraOps-Kategorien der Rolle (Array). |
| `primaryGovernanceCategory` | `Get-GdapRoleTierClassification.ps1` | Nein (informativ) | Höchstpriorisierte Kategorie gemäß fester Reihenfolge (`global`, `readOnly`, `identity`, `securityAndCompliance`, `devices`, `collaboration`, `other`). Steuert die Template-Aufteilung **nicht**. |
| `activeAssignmentSecurityGroupName` | `Get-GdapRoleTierClassification.ps1` | Nein (verworfen) | Berechneter Name `GDAP-<Segment2>-IAM-<Rolle>-Active`. Laut Codekommentar verworfen, da ZIAM Mitgliedschaften direkt verwaltet und role-assignable Gruppen kein Group-Nesting unterstützen. |
| `eligibleAssignmentSecurityGroupName` | `Get-GdapRoleTierClassification.ps1` | Nein (verworfen) | Berechneter Name `GDAP-<Segment2>-IAM-<Rolle>-Eligble` (Schreibweise ohne zweites `i` stammt aus dem Skript). Ebenfalls verworfen und ungenutzt. |
| `restrictedAdminUnitDisplayName` | `Get-GdapRoleTierClassification.ps1` | Nein (verworfen) | Fester Wert `T0-GDAP-IAM-SecurityGroups`. Wird von `Deploy-GdapPimGroups.ps1` nicht verwendet; role-assignable Zielgruppen dürfen laut Prüfung in `Deploy-GdapPimGroups.ps1` gerade **nicht** in einer Restricted Administrative Unit liegen. |
| `roleAssignableSecurityGroupObjectId` | `Deploy-GdapPimGroups.ps1` | **Ja**, zwingend in `CurrentDeployment` | Object ID (`id`) der Sicherheitsgruppe im Governance Tenant. Fehlt in der Rollendefinition und wird erst beim Deployment aus Microsoft Graph eingetragen. |

### Warum `Deploy-GdapPimGroups.ps1` eine separate `CurrentDeployment`-Datei schreibt

`Deploy-GdapPimGroups.ps1` prüft vor der Anmeldung, dass Eingabe- und Ausgabepfad nicht auf dieselbe Datei zeigen (`Input and output paths must be different.`). Dadurch bleibt die fachliche Rollendefinition (`<TenantGroup>_gdap_pimRoleAssignments.json`) strikt vom tatsächlich im Tenant ausgerollten Zustand (`current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json`) getrennt:

1. **Ergänzte Object IDs**: Nur `CurrentDeployment` enthält je Eintrag das Feld `roleAssignableSecurityGroupObjectId` mit der echten Gruppen-GUID aus Microsoft Entra ID.
2. **Bestätigter Gruppenname**: `roleAssignableSecurityGroupName` wird mit dem tatsächlichen `displayName` der Gruppe aus Microsoft Graph überschrieben.
3. **Garantiertes JSON-Array**: `Deploy-GdapPimGroups.ps1` serialisiert immer ein JSON-Array (`[ ... ]`, UTF-8 ohne BOM), auch wenn die Eingabedatei bei nur einer einzelnen Rolle aus `Get-GdapRoleTierClassification.ps1` als einzelnes JSON-Objekt (`{ ... }`) vorlag.
4. **Vollständigkeitsschutz**: Die Datei wird erst dann atomar geschrieben, wenn alle Gruppen des Laufs erfolgreich gefunden oder angelegt wurden; unter `-WhatIf` oder nach abgelehnter Rückfrage (`-Confirm`) wird sie nicht geschrieben.

## Voraussetzungen

Alle Angaben basieren ausschließlich auf den Anforderungen im Skriptcode:

- **PowerShell-Version**: `Deploy-GdapPimGroups.ps1` und `governanceTemplates\New-GovernancePolicyTemplate.ps1` setzen **PowerShell 7.2 oder neuer** voraus (`#Requires -Version 7.2`). `Get-GdapRoleTierClassification.ps1` enthält keine `#Requires`-Direktive, sollte für einen durchgängigen Lauf im selben Terminal aber ebenfalls in `pwsh` gestartet werden. (Für den späteren Handshake in [governanceRelationships/README.md](../governanceRelationships/README.md) ist PowerShell 7.6 erforderlich.)
- **PowerShell-Modul**: `Microsoft.Graph.Authentication` (`#Requires -Modules Microsoft.Graph.Authentication` in `Deploy-GdapPimGroups.ps1` und `New-GovernancePolicyTemplate.ps1`). `Get-GdapRoleTierClassification.ps1` benötigt kein Graph-Modul.
- **Netzwerkzugriff**:
  - `Get-GdapRoleTierClassification.ps1`: ausgehender HTTPS-Abruf (ohne Anmeldung) auf `https://raw.githubusercontent.com/Cloud-Architekt/AzurePrivilegedIAM/refs/heads/main/Classification/Classification_EntraIdDirectoryRoles.json`.
  - `Deploy-GdapPimGroups.ps1`: Zugriff auf `https://graph.microsoft.com/v1.0` und interaktive Anmeldung am Governance Tenant.
  - `New-GovernancePolicyTemplate.ps1`: Zugriff auf `https://graph.microsoft.com/beta` sowie `https://login.microsoftonline.com/<tenant>/v2.0/.well-known/openid-configuration`.
- **Microsoft-Graph-Berechtigungen (delegiert)**:
  - `Deploy-GdapPimGroups.ps1`: `Group.ReadWrite.All` im Governance Tenant (`Connect-MgGraph -ContextScope Process`).
  - `New-GovernancePolicyTemplate.ps1`: `TenantGovernance-PolicyTemplate.ReadWrite.All` im Governance Tenant (`Connect-MgGraph -ContextScope Process`).
  - Beide Skripte verwenden ausschließlich delegierte Benutzeranmeldung ohne App-Registrierung, Secret oder Zertifikat.
- **Entra-Verzeichnisrollen und Admin-Consent**: Welche Entra-Rolle das angemeldete Konto im Governance Tenant zum Anlegen von Gruppen mit `isAssignableToRole = true` und zum Schreiben von Governance Policy Templates mindestens besitzen muss und ob vorab eine Administratoreinwilligung erteilt sein muss, wird im Code dieser Skripte nicht geprüft (siehe [Nicht geprüft und offene Punkte](#nicht-geprüft-und-offene-punkte)).

## Schritt für Schritt

Ersetzen Sie in allen Beispielen `<tenant>.onmicrosoft.com` durch die Primärdomäne des Governance Tenants und `<TenantGroup>` durch das Präfix der jeweiligen Tenant-Gruppe:

- `Bnk` für Bank-Tenants (`tenantGroupBank`)
- `Atr` für Inhouse-Tenants (`tenantGroupInhouse`)
- `Rss` für Resource-Tenants (`tenantGroupResource`)

### Schritt 1: Rollen definieren

- **Zweck**: Festlegen der benötigten Microsoft-Entra-Verzeichnisrollen und ihrer Zielgruppen im Governance Tenant in `.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json`. Von Hand werden nur die drei Felder `roleName`, `roleTemplateId` und `roleAssignableSecurityGroupName` gepflegt; alle weiteren Felder erzeugt Schritt 2. Der Gruppenname folgt dem Muster `GDAP-<TenantGroup>-<PIE|PIM>-<Rolle>` (wobei die Skripte im Code nur das zweite Segment nach `-` bzw. in `iam\` das Präfix `GDAP-Bnk-`, `GDAP-Atr-` oder `GDAP-Rss-` auswerten).
- **Dateivorlage und Prüfkommando**: Legen Sie die Datei mit einem JSON-Array an (Beispiel mit zwei eingebauten Microsoft-Entra-Rollen) und prüfen Sie anschließend die Lesbarkeit aus dem Repository-Root:

```json
[
  {
    "roleName": "Security Administrator",
    "roleTemplateId": "194ae4cb-b126-40b2-bd5b-6091b380977d",
    "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIE-SecurityAdministrator"
  },
  {
    "roleName": "Global Reader",
    "roleTemplateId": "f2ef992c-3afb-46b9-b7cf-a126ee74c451",
    "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIM-GlobalReader"
  }
]
```

```powershell
$readParams = @{
    LiteralPath = '.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json'
    Raw         = $true
}
Get-Content @readParams | ConvertFrom-Json | Format-Table roleName, roleTemplateId, roleAssignableSecurityGroupName
```

- **Was zu sehen sein sollte**: Eine Tabelle mit allen eingetragenen Rollen, nicht-leeren `roleTemplateId`-Werten und den Gruppennamen mit `<TenantGroup>` an zweiter Stelle nach dem ersten Bindestrich.
- **Prüfung**: Keine `roleTemplateId` darf doppelt vorkommen, und jeder Eintrag muss `roleAssignableSecurityGroupName` (nicht `securityGroupName`) enthalten.
- **Was schiefgehen kann**: Ungültiges JSON (z. B. fehlendes Komma), ein fehlender Bindestrich in `roleAssignableSecurityGroupName` oder eine falsche Groß-/Kleinschreibung im Präfix `GDAP-Bnk-`, `GDAP-Atr-` bzw. `GDAP-Rss-` (führt später in `iam\New-IamTechnischeFunktionsrollen.ps1` zum Abbruch).

### Schritt 2: Klassifizierung mit `Get-GdapRoleTierClassification.ps1` ergänzen

- **Zweck**: Lädt die EntraOps-Klassifizierungsdatei `Classification_EntraIdDirectoryRoles.json` per HTTPS von GitHub, ordnet jede Rolle über `roleTemplateId` zu und ergänzt `eamTierLevelName`, `eamTierLevelTagValue`, `entraOpsCategories`, `primaryGovernanceCategory` sowie die drei verworfenen IAM-/AU-Felder. Da das Skript die Eingabedatei vollständig in den Arbeitsspeicher liest, bevor `Out-File` schreibt, **darf `-OutputFile` die Eingabedatei direkt überschreiben**. Das Skript unterstützt **kein** `-WhatIf`.
- **Befehl**:

```powershell
$classifyParams = @{
    json       = '.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json'
    OutputFile = '.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json'
}
.\gdap\Get-GdapRoleTierClassification.ps1 @classifyParams
```

- **Was zu sehen sein sollte**: Das Skript gibt die angereicherten Rollenobjekte (`return $result`) direkt in der Konsole aus und überschreibt gleichzeitig die Zieldatei mit jeweils zehn Eigenschaften pro Rolle.
- **Prüfung**: Öffnen Sie die Datei oder prüfen Sie `git diff`: Jede Rolle muss ein gefülltes numerisches `eamTierLevelTagValue` (`"0"` oder `"1"`) und eine `primaryGovernanceCategory` besitzen. Enthält die Datei nur eine einzige Rolle, schreibt `ConvertTo-Json` ein einzelnes JSON-Objekt `{ ... }` statt eines Arrays `[ ... ]`; `Deploy-GdapPimGroups.ps1` verarbeitet beides.
- **Was schiefgehen kann**: Kein Internet-/Proxy-Zugriff auf `raw.githubusercontent.com`; `roleTemplateId` ist nicht im EntraOps-Katalog enthalten (`At least one category must be provided.`); `-OutputFile` wurde weggelassen (`Out-File` schlägt mit leerem Pfad fehl); oder eine versehentlich als Eingabe übergebene `CurrentDeployment`-Datei verliert ihre `roleAssignableSecurityGroupObjectId`, weil `Select-Object` nur die zehn Standardfelder behält.

### Schritt 3: Sicherheitsgruppen mit `Deploy-GdapPimGroups.ps1` bereitstellen

- **Zweck**: Stellt sicher, dass für jeden Eintrag in der Rollendefinition eine role-assignable Sicherheitsgruppe (`securityEnabled = true`, `mailEnabled = false`, `isAssignableToRole = true`, zugewiesene Mitgliedschaft) im Governance Tenant existiert, und speichert das Ergebnis mit `roleAssignableSecurityGroupObjectId` in `CurrentDeployment`. Verzeichnisrollen oder PIM-Richtlinien im Governance Tenant weist das Skript **nicht** zu.
- **Regeln für Pfade und bestehende Gruppen**:
  - **Pfadregel**: `-GdapPimRoleConfiguration` und `-OutputPath` **müssen unterschiedlich sein** (`Input and output paths must be different.`). Zudem muss das Zielverzeichnis `.\gdap\<tenant>.onmicrosoft.com\current` bereits existieren, sonst bricht das Skript vor der Anmeldung mit `Output directory '...' does not exist.` ab (einmalig anlegen, falls der Unterordner `current` noch fehlt).
  - **Bestehende Gruppen**: Existiert im Governance Tenant bereits genau eine Gruppe mit demselben `displayName`, legt das Skript keine zweite an, sondern übernimmt deren Object ID (`Using existing group '<Name>' (<Id>).`) – vorausgesetzt, sie ist eine nicht-mailaktivierte Sicherheitsgruppe ohne dynamische Mitgliedschaft mit `isAssignableToRole = true` und liegt in keiner Restricted Administrative Unit (`isMemberManagementRestricted = true`). Bei Abweichungen oder mehreren gleichnamigen Gruppen bricht das Skript mit Fehler ab.
- **Befehl (Vorschau mit `-WhatIf`)**: Hinweis: Auch unter `-WhatIf` führt das Skript `Connect-MgGraph` und alle lesenden Graph-Abfragen (`GET /groups`, ggf. `GET .../memberOf/microsoft.graph.administrativeUnit`) aus; es unterdrückt nur das Anlegen fehlender Gruppen (`POST /groups`) und das Schreiben der `CurrentDeployment`-Datei.

```powershell
$deployParams = @{
    TenantFqdn               = '<tenant>.onmicrosoft.com'
    GdapPimRoleConfiguration = '.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json'
    OutputPath               = '.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json'
}
.\gdap\Deploy-GdapPimGroups.ps1 @deployParams -WhatIf
```

- **Befehl (echter Lauf)**:

```powershell
.\gdap\Deploy-GdapPimGroups.ps1 @deployParams
```

- **Was zu sehen sein sollte**: Unter `-WhatIf` erscheint je fehlender Gruppe `What if: Performing the operation "Create security group; isAssignableToRole=True" on target "..."` sowie am Ende eine `What if`-Meldung für den Dateiexport (bei bereits vorhandenen Gruppen `Using existing group ...`). Im echten Lauf meldet das Skript am Ende `Saved deployment configuration to '...CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json'.` und gibt das Ergebnisarray auf der Pipeline aus.
- **Prüfung**: Die Datei unter `.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` existiert und hat einen aktuellen Zeitstempel (siehe Detailprüfung in Schritt 4).
- **Was schiefgehen kann**: Der Unterordner `current` existiert noch nicht; Eingabe- und Ausgabepfad sind identisch; Anmeldung im falschen Tenant oder ohne Scope `Group.ReadWrite.All`; fehlende Berechtigung zum Anlegen von `isAssignableToRole`-Gruppen; Namenskonflikt mit einer bereits vorhandenen Standard-Sicherheitsgruppe; oder eine abgelehnte Bestätigung unter `-Confirm` (dann gibt das Skript eine Warnung aus und schreibt keine Ausgabedatei).

### Schritt 4: `CurrentDeployment`-Datei prüfen

- **Zweck**: Vor dem Start des Template-Skripts sicherstellen, dass alle Pflichtfelder vorhanden sind, die `governanceTemplates\New-GovernancePolicyTemplate.ps1` vor dem ersten Graph-Schreibzugriff einfordert (`roleName`, eindeutige `roleTemplateId`, numerisches `eamTierLevelTagValue`, nicht-leere `roleAssignableSecurityGroupObjectId`).
- **Befehl**:

```powershell
$checkParams = @{
    LiteralPath = '.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json'
    Raw         = $true
}
Get-Content @checkParams | ConvertFrom-Json | Format-Table roleName, roleTemplateId, eamTierLevelTagValue, roleAssignableSecurityGroupObjectId
```

- **Was zu sehen sein sollte**: Mindestens eine Zeile; in jeder Zeile sind `roleName`, `roleTemplateId`, eine reine Ziffernfolge in `eamTierLevelTagValue` (`0` oder `1`) und eine GUID in `roleAssignableSecurityGroupObjectId` gefüllt.
- **Prüfung**: Keine Zeile darf ein leeres `roleAssignableSecurityGroupObjectId` oder ein leeres/nicht-numerisches `eamTierLevelTagValue` aufweisen, und keine `roleTemplateId` darf mehrfach auftauchen.
- **Was schiefgehen kann**: Die Datei fehlt oder ist veraltet, weil Schritt 3 nur mit `-WhatIf` ausgeführt wurde; oder `eamTierLevelTagValue` ist `$null`/leer, weil Schritt 2 übersprungen wurde.

### Schritt 5: Übergabe an `New-GovernancePolicyTemplate.ps1` (und Einordnung für `iam\`)

- **Zweck**: Übergibt die geprüfte `CurrentDeployment`-Datei an `governanceTemplates\New-GovernancePolicyTemplate.ps1`, um die Governance Policy Templates (`<TenantGroup>-Tier<n>-<nn>`) im Governance Tenant zu erstellen, zu aktualisieren oder zu leeren und die Graph-Antworten als lokale JSON-Kopien abzulegen. Das Zielverzeichnis `.\governanceTemplates\<tenant>.onmicrosoft.com` muss vor dem Aufruf existieren. Alle Details zum Reconcile-Modell, zur Zehnergrenze je Template und zur Beta-API beschreibt [governanceTemplates/README.md](../governanceTemplates/README.md).
- **Befehl (Vorschau mit `-WhatIf`)**:

```powershell
$templateParams = @{
    TenantFqdn            = '<tenant>.onmicrosoft.com'
    CurrentDeploymentPath = '.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json'
    TemplateDirectory     = '.\governanceTemplates\<tenant>.onmicrosoft.com'
    TenantGroup           = '<TenantGroup>'
}
.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @templateParams -WhatIf
```

- **Befehl (echter Lauf)**:

```powershell
.\governanceTemplates\New-GovernancePolicyTemplate.ps1 @templateParams
```

- **Was zu sehen sein sollte**: Unter `-WhatIf` meldet das Skript je betroffenem Template die geplante Aktion (`Template erstellen`, `Template aktualisieren`, `Zuweisungen leeren`) und schließt mit `Abgleich abgeschlossen: ... nur geplant (WhatIf).` ab. Im echten Lauf protokolliert es `Erstelle Template:` bzw. `Aktualisiere Template:`, speichert je geschriebenem Template `Gespeichert: ...\<TenantGroup>-Tier<n>-<nn>.json` und gibt die Zusammenfassung aus.
- **Prüfung**: Ein unmittelbar wiederholter Lauf mit denselben Parametern meldet ausschließlich unveränderte Templates (`0 erstellt, 0 aktualisiert, 0 geleert, <n> unverändert.`), und unter `.\governanceTemplates\<tenant>.onmicrosoft.com\` liegen die JSON-Kopien der geschriebenen Templates.
- **Was schiefgehen kann**: `-TenantGroup` passt nicht zur übergebenen `CurrentDeployment`-Datei (das Skript prüft den Dateinamen nicht gegen `-TenantGroup`, Standardwert ist `Bnk`); das Verzeichnis `-TemplateDirectory` fehlt; der Scope `TenantGovernance-PolicyTemplate.ReadWrite.All` fehlt; oder eine frisch erstellte Gruppe ist auch nach den automatischen Wiederholungsversuchen in Microsoft Graph noch nicht repliziert (`Group <id> does not exist`).

**Weiterverarbeitung durch `iam\` (Schritt `03.03`)**: Parallel zu den Governance Policy Templates nutzen die Skripte im Ordner [iam](../iam/README.md) dieselbe `CurrentDeployment`-Datei rein lokal (ohne Microsoft-Graph-Aufruf) für das Onboarding nach ZIAM/OneIM. `iam\New-GdapIamSecurityGroups.ps1` liest über `-GdapGroupDefinition` die Felder `roleAssignableSecurityGroupName` und `roleAssignableSecurityGroupObjectId`, ergänzt neue Gruppen um ZIAM-Standardattribute und erhält bereits gepflegte Beschreibungen aus `-CurrentIamGroups`; anschließend prüft `iam\New-IamTechnischeFunktionsrollen.ps1` anhand derselben Datei (`roleName`, `roleAssignableSecurityGroupName` mit exaktem Präfix `GDAP-Bnk-`, `GDAP-Atr-` oder `GDAP-Rss-`, `roleAssignableSecurityGroupObjectId`) die Übereinstimmung mit der ZIAM-Gruppendatei und erzeugt die Technischen Funktionsrollen, aus denen `New-IamSecurityGroupCsvFromTemplate.ps1` und `New-IamTechnischeFunktionsrollenCsvFromTemplate.ps1` die CSV-Massenimporte erstellen.

## Neue Rolle hinzufügen

Das folgende Beispiel ergänzt die Rolle `Teams Administrator` (`roleTemplateId`: `69091246-20e8-4a56-aa4d-066075b2a7a8`) für eine Tenant-Gruppe `<TenantGroup>`.

1. **Eintrag in `.\gdap\<tenant>.onmicrosoft.com\<TenantGroup>_gdap_pimRoleAssignments.json` anhängen**:

```json
{
  "roleName": "Teams Administrator",
  "roleTemplateId": "69091246-20e8-4a56-aa4d-066075b2a7a8",
  "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIE-TeamsAdministrator"
}
```

2. **Nach `Get-GdapRoleTierClassification.ps1`** (Eintrag in derselben Datei):

```json
{
  "roleName": "Teams Administrator",
  "roleTemplateId": "69091246-20e8-4a56-aa4d-066075b2a7a8",
  "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIE-TeamsAdministrator",
  "activeAssignmentSecurityGroupName": "GDAP-<TenantGroup>-IAM-TeamsAdministrator-Active",
  "eligibleAssignmentSecurityGroupName": "GDAP-<TenantGroup>-IAM-TeamsAdministrator-Eligble",
  "eamTierLevelName": "ManagementPlane",
  "eamTierLevelTagValue": "1",
  "entraOpsCategories": [
    "collaboration"
  ],
  "primaryGovernanceCategory": "collaboration",
  "restrictedAdminUnitDisplayName": "T0-GDAP-IAM-SecurityGroups"
}
```

3. **Nach `Deploy-GdapPimGroups.ps1`** (Eintrag in `.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json`): Die bestehenden Gruppen werden wiederverwendet, die neue Gruppe wird in Microsoft Entra ID angelegt und erhält ihre Object ID:

```json
{
  "roleName": "Teams Administrator",
  "roleTemplateId": "69091246-20e8-4a56-aa4d-066075b2a7a8",
  "roleAssignableSecurityGroupName": "GDAP-<TenantGroup>-PIE-TeamsAdministrator",
  "activeAssignmentSecurityGroupName": "GDAP-<TenantGroup>-IAM-TeamsAdministrator-Active",
  "eligibleAssignmentSecurityGroupName": "GDAP-<TenantGroup>-IAM-TeamsAdministrator-Eligble",
  "eamTierLevelName": "ManagementPlane",
  "eamTierLevelTagValue": "1",
  "entraOpsCategories": [
    "collaboration"
  ],
  "primaryGovernanceCategory": "collaboration",
  "restrictedAdminUnitDisplayName": "T0-GDAP-IAM-SecurityGroups",
  "roleAssignableSecurityGroupObjectId": "<gruppen-object-id>"
}
```

4. **Nach `New-GovernancePolicyTemplate.ps1`**: Da `eamTierLevelTagValue` den Wert `"1"` hat, sortiert das Skript die Rolle per First-Fit in das erste vorhandene Template `<TenantGroup>-Tier1-<nn>` mit weniger als zehn Rollen ein (oder legt `<TenantGroup>-Tier1-01` bzw. die nächste freie Teilnummer neu an). In der gespeicherten Graph-Antwort `.\governanceTemplates\<tenant>.onmicrosoft.com\<TenantGroup>-Tier1-01.json` erscheint die Zuweisung wie folgt (bestehende Rollen in anderen Templates bleiben unberührt):

```json
{
  "id": "<template-id>",
  "displayName": "<TenantGroup>-Tier1-01",
  "description": "",
  "version": "1",
  "multiTenantApplicationsToProvision": [],
  "delegatedAdministrationRoleAssignments": [
    {
      "groupDisplayName": "GDAP-<TenantGroup>-PIE-TeamsAdministrator",
      "roleTemplates": [
        {
          "id": "69091246-20e8-4a56-aa4d-066075b2a7a8",
          "name": "Teams Administrator"
        }
      ],
      "group": {
        "id": "<gruppen-object-id>"
      }
    }
  ]
}
```

## Rolle entfernen oder ändern

Die Skripte setzen ausschließlich die im Code implementierten Operationen um:

- **Rolle entfernen**:
  - Wird ein Eintrag aus `<TenantGroup>_gdap_pimRoleAssignments.json` gelöscht (mindestens eine Rolle muss in der Datei verbleiben, sonst brechen `Deploy-GdapPimGroups.ps1` und `New-GovernancePolicyTemplate.ps1` mit Fehler ab), verschwindet die Rolle nach `Get-GdapRoleTierClassification.ps1` und `Deploy-GdapPimGroups.ps1` auch aus der `CurrentDeployment`-Datei.
  - **Sicherheitsgruppen in Microsoft Entra ID**: `Deploy-GdapPimGroups.ps1` führt ausschließlich `GET`- und `POST`-Aufrufe aus. Die zuvor angelegte Sicherheitsgruppe im Governance Tenant wird **weder gelöscht noch geändert**.
  - **Governance Policy Templates**: `New-GovernancePolicyTemplate.ps1` entfernt die entfallene `roleTemplateId` per `PATCH` aus ihrem bisherigen Template (wodurch dessen `version` in Microsoft Graph steigt). Enthält das Template danach keine einzige Rolle mehr, wird `delegatedAdministrationRoleAssignments` geleert (`[]`), das Template selbst aber **nicht gelöscht** und später für neue Rollen desselben Tiers wiederverwendet.
  - **Wirkung in Member-Tenants**: Bestehende Governance-Beziehungen halten einen Snapshot des Templates; eine Änderung am Template wirkt im verwalteten Tenant erst nach einem erneuten Lauf von `governanceRelationships\Invoke-GovernanceHandshake.ps1` und der Annahme des neuen Governance Requests (siehe [governanceRelationships/README.md](../governanceRelationships/README.md)).
- **Rolle ändern**:
  - **Geänderter `roleAssignableSecurityGroupName`**: `Deploy-GdapPimGroups.ps1` benennt die bisherige Gruppe in Microsoft Entra ID **nicht** um, sondern sucht bzw. erstellt eine Gruppe mit dem neuen Namen und schreibt deren neue `roleAssignableSecurityGroupObjectId` in `CurrentDeployment` (die alte Gruppe bleibt im Tenant bestehen). `New-GovernancePolicyTemplate.ps1` erkennt die geänderte Gruppen-ID über die Zuweisungssignatur und aktualisiert das bestehende Template per `PATCH`, ohne die Rolle in ein anderes Template zu verschieben.
  - **Geändertes Tier (`eamTierLevelTagValue`)**: `New-GovernancePolicyTemplate.ps1` entfernt die Rolle aus ihrem bisherigen Tier-Template und ordnet sie per First-Fit einem Template des neuen Tiers zu.
  - **Geänderter `roleName` bei gleicher `roleTemplateId`**: Da die Signatur in `New-GovernancePolicyTemplate.ps1` aus Gruppen-ID, `roleTemplateId` und `roleName` gebildet wird, löst ein geänderter Rollenname ein `PATCH` auf dem bestehenden Template aus.

## Wiederholbarkeit und Fehlerbehandlung

| Skript | Sicher wiederholbar? | Verhalten bei Wiederholung und Fehlern |
| --- | --- | --- |
| `Get-GdapRoleTierClassification.ps1` | **Ja**, solange die drei Eingabefelder vorhanden sind (nicht auf eine `CurrentDeployment`-Datei anwenden, da sonst `roleAssignableSecurityGroupObjectId` entfällt). | Setzt weder `Set-StrictMode` noch `$ErrorActionPreference = 'Stop'`. Fehlen Kategorien (etwa bei unbekannter `roleTemplateId`), bricht `Get-PrimaryGovernanceCategory` per `throw` ab, bevor `Out-File` ausgeführt wird. Es wird ohne temporäre Zwischendatei direkt per `Out-File` geschrieben und es gibt keine automatische Wiederholung beim GitHub-Download. |
| `Deploy-GdapPimGroups.ps1` | **Ja** (idempotent). | Setzt `Set-StrictMode -Version Latest` und `$ErrorActionPreference = 'Stop'`. Prüft Pfade und Pflichtfelder vor `Connect-MgGraph`. Bereits vorhandene kompatible Gruppen werden über `displayName` wiederverwendet und pro Lauf in `$groupCache` zwischengespeichert. **Nicht transaktional über mehrere Gruppen**: Bricht der Lauf bei Gruppe `N` ab, bleiben die in diesem Lauf bereits neu erstellten Gruppen `1..N-1` in Entra ID bestehen, während die `CurrentDeployment`-Datei **nicht** geschrieben wird; der nächste Lauf übernimmt die Gruppen `1..N-1` und legt den Rest an. Wiederholt `Invoke-MgGraphRequest` bis zu 7-mal (Wartezeit `2, 4, 8, 16, 32, 60` s) bei HTTP `429` sowie bei Replikationsverzögerung neu angelegter Gruppen (`404` oder `400` mit `ResourceNotFound` / `does not exist` / `not found`). Schreibt `CurrentDeployment` am Ende atomar über eine `.gdap-deployment-<guid>.tmp`-Datei. |
| `governanceTemplates\New-GovernancePolicyTemplate.ps1` | **Ja** (idempotent). | Setzt `Set-StrictMode -Version Latest` und `$ErrorActionPreference = 'Stop'`. Validiert das gesamte `CurrentDeployment` vor dem ersten Schreibaufruf. Unveränderte Templates werden per Signaturvergleich ohne Schreibaufruf übersprungen (keine neue Template-Version). Wiederholt Graph-Aufrufe bis zu 7-mal (`4, 8, 16, 30, 30, 30` s) bei HTTP `429` und bei `Group <id> does not exist`. Bei Abbruch zwischen zwei Tiers bleiben bereits aktualisierte Tiers bestehen; ein erneuter Lauf gleicht den Rest ab. |

## Fehlersuche

| Symptom / Fehlermeldung | Ursache | Maßnahme |
| --- | --- | --- |
| `CurrentDeployment` ist nicht gefüllt, fehlt oder enthält keine Object IDs (`<Rolle>: roleAssignableSecurityGroupObjectId fehlt (Gruppe bereits deployed?)` bzw. `Das Current Deployment enthält keine Rollen.`) | `Deploy-GdapPimGroups.ps1` wurde noch nicht ohne `-WhatIf` ausgeführt (unter `-WhatIf` oder abgelehntem `-Confirm` wird keine Datei geschrieben), oder an `New-GovernancePolicyTemplate.ps1` wurde die Eingabedatei statt `current\CurrentDeployment_...json` übergeben. | `Deploy-GdapPimGroups.ps1` ohne `-WhatIf` ausführen und in `-CurrentDeploymentPath` auf `.\gdap\<tenant>.onmicrosoft.com\current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` verweisen. |
| Input- und Output-Datei sind identisch (`Input and output paths must be different.`) | In `Deploy-GdapPimGroups.ps1` verweisen `-GdapPimRoleConfiguration` und `-OutputPath` auf dieselbe Datei. | Als `-OutputPath` eine eigene Zieldatei unter `.\gdap\<tenant>.onmicrosoft.com\current\` angeben. |
| `Output directory '...' does not exist.` oder Validierungsfehler bei `-TemplateDirectory` | Der Zielordner `gdap\<tenant>.onmicrosoft.com\current` bzw. `governanceTemplates\<tenant>.onmicrosoft.com` existiert noch nicht. | Fehlenden Ordner vor dem Skriptlauf einmalig mit `New-Item -ItemType Directory` anlegen. |
| `Each configuration entry requires a nonempty string property 'roleAssignableSecurityGroupName'.` oder Null-Referenz bei `.Split("-")` | Ein JSON-Eintrag verwendet ein veraltetes Feld (z. B. `securityGroupName`) oder lässt `roleAssignableSecurityGroupName` leer. | Feldnamen in `<TenantGroup>_gdap_pimRoleAssignments.json` auf `roleAssignableSecurityGroupName` (`GDAP-<TenantGroup>-<PIE\|PIM>-<Rolle>`) korrigieren. |
| `At least one category must be provided.` oder `<Rolle>: eamTierLevelTagValue fehlt oder ist keine Zahl` | `roleTemplateId` wurde im EntraOps-Katalog nicht gefunden, oder `Get-GdapRoleTierClassification.ps1` wurde nach dem Hinzufügen einer Rolle nicht ausgeführt. | `roleTemplateId` gegen die eingebaute Microsoft-Entra-Rollen-ID prüfen und Schritt 2 sowie Schritt 3 erneut ausführen. |
| `Group '...' has an incompatible isAssignableToRole value...`, `... must be a non-mail-enabled security group.`, `... must use assigned membership...` oder `Multiple groups have displayName '...'` | Im Governance Tenant existiert bereits mindestens eine gleichnamige Gruppe mit unpassenden Eigenschaften (`isAssignableToRole` lässt sich nachträglich nicht ändern) oder eine Namensdublette. | Konfliktgruppe(n) im Governance Tenant bereinigen oder in der Rollendefinition einen eindeutigen neuen Gruppennamen vergeben. |
| `Target group '...' belongs to restricted administrative unit '...'. A PIM target must remain outside restricted units.` | Die gefundene role-assignable Gruppe ist Mitglied einer Administrative Unit mit `isMemberManagementRestricted = true`. | Gruppe im Governance Tenant aus der Restricted Administrative Unit entfernen und `Deploy-GdapPimGroups.ps1` erneut starten. |
| `Group <id> does not exist` in `New-GovernancePolicyTemplate.ps1` trotz erfolgreichem Gruppen-Deployment | Eine neu angelegte Gruppe ist dem Tenant-Governance-Dienst nach 7 Versuchen noch nicht bekannt, oder `-TenantFqdn` unterscheidet sich zwischen Schritt 3 und Schritt 5. | Prüfen, dass derselbe `-TenantFqdn` verwendet wird, kurz warten und `New-GovernancePolicyTemplate.ps1` erneut ausführen. |

## Sicherheit

- **Tenant-Änderungen**: `Get-GdapRoleTierClassification.ps1` nimmt keinerlei Änderungen an einem Tenant vor. `Deploy-GdapPimGroups.ps1` legt im Governance Tenant (`-TenantFqdn`) Sicherheitsgruppen mit `isAssignableToRole = true` an; selbst unter `-WhatIf` meldet es sich interaktiv an und liest Gruppen sowie Administrative Units. `New-GovernancePolicyTemplate.ps1` erstellt, ändert und leert Governance Policy Templates im Governance Tenant. Verwaltete Member-Tenants werden von keinem Skript in `gdap\` oder `governanceTemplates\` direkt angesprochen.
- **Versionierung in Git und was niemals committet werden darf**:
  - Dateien unter den regulären Atruvia-Tenant-Ordnern (`gdap\<tenant>.onmicrosoft.com\`, einschließlich `current\CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json`) werden durch Atruvia in Git versioniert, um den bereitgestellten Konfigurationsstand nachvollziehbar zu halten.
  - **Niemals committen**: Lab-, Demo- und Testordner (z. B. persönliche Test-Tenant-Ordner oder `Demo_*`-Dateien) einschließlich ihrer generierten `CurrentDeployment`- und Template-Dateien mit Tenant- oder Object-IDs, Logdateien (`-LogPath`), temporäre `.tmp`-Dateien sowie Geheimnisse, Zugangsdaten oder Tokens dürfen niemals in Git committet oder in persönliche Remotes gepusht werden. Da `.gitignore` im Repository derzeit nur `tmp/` und `todo.md` ausschließt, vor jedem Commit `git status --short` kontrollieren.
- **Least Privilege und Sitzungslebensdauer**:
  - Beide Graph-Skripte nutzen delegierte Anmeldung mit `ContextScope = 'Process'`; Tokens werden nicht in Dateien oder Logs geschrieben, bleiben aber bis zum Ende des `pwsh`-Prozesses (oder einem manuellen `Disconnect-MgGraph`) aktiv.
  - Nur die jeweils benötigten Scopes verwenden (`Group.ReadWrite.All` für Schritt 3, `TenantGovernance-PolicyTemplate.ReadWrite.All` für Schritt 5) und privilegierte Rollen im Governance Tenant nur zeitlich begrenzt aktivieren.
  - Mitgliedschaften der erzeugten `GDAP-*`-Gruppen gewähren nach abgeschlossenem Handshake delegierte Administratorrechte in allen zugeordneten Member-Tenants und dürfen daher ausschließlich über den vorgesehenen ZIAM-/PIM-Prozess vergeben werden.

## Nicht geprüft und offene Punkte

- **Bestandsdateien im Alt-Schema und abweichender Rollenstand**: Die Datei `Atr_gdap_pimRoleAssignments.json` sowie die lokal geänderte `Demo_gdap_pimRoleAssignments.json` verwenden das Feld `securityGroupName` anstelle von `roleAssignableSecurityGroupName` und können von den aktuellen Skripten `Get-GdapRoleTierClassification.ps1` und `Deploy-GdapPimGroups.ps1` nicht verarbeitet werden. Zudem enthält `Bnk_gdap_pimRoleAssignments.json` im aktuellen Repository-Stand nur eine Rolle, während die zugehörige `CurrentDeployment_Bnk_gdap_pimRoleAssignments.json` 30 Rollen umfasst.
- **Bedeutung von `PIE` gegenüber `PIM` im Gruppennamen**: Nicht geprüft (nicht aus dem Code ableitbar) – in den vorhandenen Konfigurationsdateien treten sowohl `GDAP-<TenantGroup>-PIE-<Rolle>` als auch `GDAP-<TenantGroup>-PIM-<Rolle>` auf; die Skripte prüfen im Code lediglich das zweite Namenssegment nach `-` bzw. in `iam\` das Präfix `GDAP-Bnk-`, `GDAP-Atr-` oder `GDAP-Rss-`.
- **Erforderliche Entra-Verzeichnisrollen und Admin-Consent**: Nicht geprüft – aus dem Code gehen nur die delegierten Scopes `Group.ReadWrite.All` und `TenantGovernance-PolicyTemplate.ReadWrite.All` hervor; welche Entra-Rolle das ausführende Konto mindestens benötigt und wie die Administratoreinwilligung bereitgestellt wird, ist im Code nicht hinterlegt.
- **Lizenzanforderungen**: Nicht geprüft – keines der Skripte prüft vorausgesetzte Lizenzen (etwa Microsoft Entra ID P2 oder Microsoft Entra ID Governance) im Governance Tenant oder in Member-Tenants.
- **Ungepinnte externe EntraOps-Abhängigkeit**: Nicht geprüft – `Get-GdapRoleTierClassification.ps1` lädt `Classification_EntraIdDirectoryRoles.json` zur Laufzeit direkt vom `main`-Branch auf `raw.githubusercontent.com`; Erreichbarkeit hinter Proxy-/Firewall-Regeln, Upstream-Schemaänderungen und die Abdeckung neu eingeführter Microsoft-Entra-Rollen sind im Code nicht abgesichert.
- **Verworfene Felder in `Get-GdapRoleTierClassification.ps1`**: `activeAssignmentSecurityGroupName`, `eligibleAssignmentSecurityGroupName` (im Skript mit Schreibfehler `-Eligble`) und `restrictedAdminUnitDisplayName` werden weiterhin bei jedem Lauf erzeugt, obwohl sie laut Codekommentar verworfen sind und von keinem Folgeskript gelesen werden.
- **Plattformgrenzen und Beta-Endpunkt beim Template-Abgleich**: Nicht geprüft – die Obergrenze von zehn Rollen je Template in `New-GovernancePolicyTemplate.ps1` ist eine konservative Lösungsvorgabe und nicht gegen ein technisches Plattformlimit verifiziert; außerdem nutzt das Template-Skript den Microsoft-Graph-`beta`-Endpunkt (siehe [governanceTemplates/README.md](../governanceTemplates/README.md)).
- **Bereinigung nicht mehr benötigter Sicherheitsgruppen**: Nicht geprüft – für Gruppen, deren Rolle aus der GDAP-Definition entfernt oder umbenannt wurde, existiert im Repository kein Skript zum Rückbau in Microsoft Entra ID oder ZIAM/OneIM.
