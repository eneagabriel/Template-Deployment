#Requires -Version 7.6

<#
.SYNOPSIS
    Vollständiger End-to-End-Governance-Workflow (Onboarding und Reconciliation) zwischen Master001 und Member-Tenants.

.DESCRIPTION
    Die Verwendung der AzureApiEngine steht unter dem Vorbehalt der schriftlichen Freigabe durch Lennart.

    Invoke-GovernanceRelationship.ps1 führt den gesamten Governance-Beziehungsablauf zwischen Master001 (Governing
    Tenant) und einem oder mehreren Member-Tenants (Governed Tenants) in einem Prozess über die gemeinsam genutzten
    Module unter GovernanceToolkit\ aus:
      1. Der Member sendet im Modus onboarding eine Governance-Einladung an Master001 (oder verwendet eine gültige wieder).
      2. Master001 ermittelt die verwalteten Policy Templates der Tenant-Gruppe, gleicht sie mit aktiven Beziehungen und
         offenen Requests ab (Missing, Stale, Current, PendingRequest, Orphan, Empty, OtherGroup) und legt für fehlende
         oder veraltete Templates Governance Requests an (v1.0 mit einmaligem Rückfall auf beta).
      3. Der Member zeigt vor jeder Annahme den Snapshot im Rahmen an, nimmt bestätigte Requests an (ConfirmImpact High)
         und Master001 prüft mit Backoff den Status active.
      4. Zuletzt folgt bei vorhandenen Orphan- oder Empty-Kandidaten die Phase BEENDEN mit Voraussetzungsprüfung,
         individueller 8-Zeichen-Bestätigung je Beziehung, erneuter Master001-Prüfung, Selbstaussperrungsschutz und
         abschließender Rollenabdeckungsprüfung.

    Anmeldung mit einem Master-Konto im Member (Delegation, GDAP): Ein Master-Konto hat im Member kein Benutzerobjekt.
    Stammt das Konto laut Claim idp aus Master001 und trägt im Claim wids die Rolle 'Tenant Governance Administrator'
    oder ersatzweise 'Global Administrator' (mit WARNING), übernimmt das Toolkit die Rolle direkt aus dem Token ohne /me,
    ohne PIM-Abfrage, ohne Aktivierung und ohne zweite Anmeldung ("Rolle über Delegation im Token, Restlaufzeit N Minuten
    (begrenzt durch: Token)", RoleUsed "<Rolle> (Delegation)"). Fehlt die Rolle bei einem Konto ohne Benutzerobjekt im
    Token, stoppt der Member mit: "Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle
    nicht im Token. Gruppenmitgliedschaft im Master und die Rolle im Template prüfen."

    Beenden verwaister und leerer Beziehungen: Discovery meldet Orphan und Empty ohne Frage. Erst nach fehlerfreier
    Request-Erstellung, Annahme und Prüfung liest Invoke-TerminationPhase aktive Beziehungen im Master erneut und
    klassifiziert Orphan und Empty. Erforderlich im Member ist die Rolle 'Tenant Governance Relationship Administrator',
    ersatzweise 'Global Administrator' ('Tenant Governance Administrator' genügt nicht) sowie der optionale Scope
    TenantGovernance-Relationship.ReadWrite.All (TenantGovernance-Relationship.ReadWrite.All ist im Member optional).
    Bestätigt wird einzeln durch Eingabe (erste 8 Zeichen der Beziehungs-ID); ohne ausdrückliches Ja wird nie etwas
    beendet. Vor jedem PATCH greift der Schutz vor Selbstaussperrung, und es gibt beim Beenden keinen Rückfall auf beta.
    Scheitert bei PIM die zweite Anmeldung für die Beendigungsrolle, bleibt das gehaltene Token in Gebrauch.

    Konsolenausgabe: Reine Darstellung über GovernanceToolkit\Console.ps1.
      - Banner: VORBEREITUNG, PHASE 1 · MASTER, PHASE 2 · TEMPLATES, MEMBER n von N sowie die Schritte ABGLEICH,
        REQUESTS, ANNAHME, PRÜFUNG und BEENDEN und zuletzt ZUSAMMENFASSUNG (Einrückung: Master 0, Member 1, je Template 2).
      - ASCII-Rückfall ([OK] [FEHLER] [WARN] [INFO] [>] [?]) bei umgeleiteter Ausgabe, NO_COLOR oder nicht unterstütztem Host.
      - Zusammenfassung mit Status-Tabelle und "Anmeldungen: N (Master a, Member b)".
      - Einmaliger Hinweis "Request über beta angelegt", falls v1.0 beim Anlegen eines Requests ablehnte.
      - Logdatei (-LogPath): Klartext (UTF-8) ohne Farb-, Rahmen- und Symbolzeichen.

.PARAMETER GoverningTenantFqdn
    Pflicht. Primärer Domänenname (FQDN) oder Tenant-GUID des Master001-Tenants.

.PARAMETER GovernedTenantFqdn
    Ein oder mehrere Member-Tenants (FQDN oder Tenant-GUID), höchstens 20 je Lauf. Optional, wenn -ConfigurationPath
    gesetzt ist.

.PARAMETER ConfigurationPath
    Optionaler Pfad zur Datei governanceRelationships.json des Masters für Phase 2 (Template-Ermittlung, Abgleich,
    Requests, Annahme, Prüfung und Beenden).

.PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine (Standard: Unterordner AzureApiEngine neben dem Skript).

.PARAMETER RoleActivationDurationMinutes
    Optional (Bereich 1 bis 1440), kein Standardwert. Ohne Angabe sendet selfActivate keine eigene Dauer; verlangt der
    Tenant eine Dauer, meldet das Skript "Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes
    angeben". Das Skript liest die PIM-Richtlinie nie.

.PARAMETER RoleActivationJustification
    Begründungstext für eine eventuell erforderliche PIM-Selbstaktivierung.

.PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für die PIM-Aktivierung.

.PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für die PIM-Aktivierung.

.PARAMETER RenewExpiringRole
    Optionaler Schalter. Erlaubt das Deaktivieren und Neuaktivieren einer bald ablaufenden PIM-Rolle (< 15 Minuten).
    Ohne den Schalter deaktiviert das Skript nie eine Rolle.

.PARAMETER TimeoutMinutes
    Zeitlimit in Minuten (1 bis 240, Standard 10) je Propagations- und Aktivierungswarteschritt.

.PARAMETER LogPath
    Optionaler Dateipfad für das Klartext-Protokoll in UTF-8; das Zielverzeichnis muss existieren.

.PARAMETER Diagnostic
    Optionaler Schalter. Zeigt zusätzliche Diagnose-Detailzeilen gedämpft auf der Konsole an. Ändert weder den Ablauf
    noch die Logdatei noch die Ergebnisse.

.OUTPUTS
    Je Member ein PSCustomObject aus New-MemberResult mit Member, Status, Mode, InvitationId, InvitationReused, RoleUsed,
    RoleActivated, Duration, DurationSeconds und Message sowie Templates, TemplateCount, Created, Renewed, Current,
    Pending, Orphans, Empty, Terminated, TerminationFailed, TerminationSkipped und TerminationDeclined.

.NOTES
    Setzt PowerShell 7.6+, das gebaute AzureApiEngine-Modul und vorab erteilte Administratoreinwilligungen voraus.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GoverningTenantFqdn,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]] $GovernedTenantFqdn,

    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ConfigurationPath,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)',

    [Parameter()]
    [string] $RoleActivationTicketNumber = '',

    [Parameter()]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [switch] $RenewExpiringRole,

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = '',

    [Parameter()]
    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Gemeinsame Module des Governance Relationship Toolkits laden
# ---------------------------------------------------------------------------

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
$toolkitModules = @(
    'Diagnostics.ps1'
    'Console.ps1'
    'Engine.ps1'
    'Authentication.ps1'
    'Pim.ps1'
    'Templates.ps1'
    'Relationships.ps1'
    'Termination.ps1'
)

foreach ($moduleFile in $toolkitModules) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

# Beim Dot-Sourcing (z. B. aus Pester-Tests) werden ausschließlich die gemeinsamen Funktionen bereitgestellt.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

# Fehlende Member-/Konfigurationsangabe in interaktiven Sitzungen gezielt abfragen; nicht-interaktiv prüft Get-GovernedTenantList.
if (@($GovernedTenantFqdn).Count -eq 0 -and [string]::IsNullOrWhiteSpace($ConfigurationPath) -and (Test-InteractiveHost)) {
    $defaultConfigCandidate = Join-Path -Path $PSScriptRoot -ChildPath (Join-Path -Path $GoverningTenantFqdn -ChildPath 'governanceRelationships.json')
    $defaultConfig = if (Test-Path -LiteralPath $defaultConfigCandidate -PathType Leaf) { $defaultConfigCandidate } else { '' }
    $enteredConfig = Read-GovernanceOperatorInput -Prompt 'Pfad zu governanceRelationships.json (leer lassen, um stattdessen einen Member-FQDN einzugeben)' -ParameterName 'ConfigurationPath' -DefaultValue $defaultConfig -AllowEmpty

    if (-not [string]::IsNullOrWhiteSpace($enteredConfig)) {
        $ConfigurationPath = $enteredConfig
    }
    else {
        $enteredMember = Read-GovernanceOperatorInput -Prompt 'Member-Tenant FQDN eingeben' -ParameterName 'GovernedTenantFqdn'
        $GovernedTenantFqdn = @($enteredMember)
    }
}

# Ein Verzeichnispfad wird wie im Toolkit-Start auf die darin liegende governanceRelationships.json normiert.
if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    $ConfigurationPath = Resolve-GovernanceConfigurationFilePath -ConfigurationPath $ConfigurationPath
}

# Ziel-Member ermitteln, Obergrenze prüfen und das bereitgestellte AzureApiEngine-Modul laden.
$memberListParameters = @{
    GovernedTenantFqdn  = $GovernedTenantFqdn
    ConfigurationPath   = $ConfigurationPath
    GoverningTenantFqdn = $GoverningTenantFqdn
}
$members = @(Get-GovernedTenantList @memberListParameters)
Assert-MemberLimit -Member $members

Import-GovernanceEngine -Path $EngineModulePath

# Parameter für den End-to-End-Stapellauf vorbereiten; die Aktivierungsdauer wird nur bei expliziter Angabe übergeben.
$batchParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    GovernedTenantFqdn          = $members
    ConfigurationPath           = $ConfigurationPath
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
}

if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $batchParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

# Beim Aufruf aus Start-GovernanceToolkit.ps1 wird die bereits authentifizierte Master001-Sitzung wiederverwendet.
$toolkitSessionContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn

if ($null -ne $toolkitSessionContext) {
    $batchParameters.ToolkitSessionContext = $toolkitSessionContext
}

# Gesamtlauf ausführen, Ergebnisobjekte unverändert zurückgeben und bei Fehlern Exitcode 1 setzen.
$handshakeResults = @(Invoke-HandshakeBatch @batchParameters)
$handshakeResults

if ($null -eq $toolkitSessionContext -and @($handshakeResults | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) {
    exit 1
}
