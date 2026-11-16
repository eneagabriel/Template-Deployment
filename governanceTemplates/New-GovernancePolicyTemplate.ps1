#Requires -Version 7.2
#Requires -Modules Microsoft.Graph.Authentication

<#
.SYNOPSIS
    Gleicht Governance Policy Templates (tenantGovernancePolicyTemplate) mit dem aktuellen
    GDAP-Deployment-Zustand ab: erstellt, aktualisiert und leert sie.

.DESCRIPTION
    Das Skript gleicht den Soll-Zustand (CurrentDeployment_*_gdap_pimRoleAssignments.json)
    mit dem Ist-Zustand (alle Templates des Governance Tenants, aus Microsoft Graph gelesen) ab.

    Abgleichsmodell (ohne vorgegebene Teilnummer):
      - Rollen werden innerhalb ihres administrativen Tiers (eamTierLevelTagValue) gruppiert.
      - Bestehende Rollen werden über die roleTemplateId in ihren Templates wiedergefunden
        und bleiben dort (stabil).
      - Neue Rollen werden nach dem First-Fit-Verfahren in das erste Template des Tiers mit
        weniger als zehn Rollen einsortiert. Sind alle Templates voll, wird ein neues
        Template mit der nächsten Teilnummer angelegt.
      - Entfallene Rollen werden aus ihren Templates entfernt; ein Template ohne Soll-Rollen wird
        geleert, nicht gelöscht, und später für neue Rollen wiederverwendet.
      - Verwaltet werden nur Templates mit Namen '<TenantGroup>-Tier<n>...'; alle anderen bleiben unberührt.
      - Unveränderte Templates werden übersprungen (kein Schreibaufruf).

    Gruppierung erfolgt ausschließlich über Tier + Teilnummer. Die
    primaryGovernanceCategory bleibt informativ und steuert nichts.

    Änderungen werden über eine Signatur je Template erkannt: Gruppen-Object-ID, roleTemplateId und
    Rollenname. Der Gruppenname wird weder gesendet noch verglichen (Graph befüllt ihn).

    Das Skript arbeitet nur im Governance Tenant (-TenantFqdn). Verwaltete Tenants werden nicht
    angesprochen; die Gruppen werden über ihre Object ID im Governance Tenant referenziert.

.PARAMETER TenantFqdn
    Pflicht. FQDN des Governance Tenants, in dem die Anmeldung erfolgt und die Templates liegen.

.PARAMETER CurrentDeploymentPath
    Pflicht. Pfad zur CurrentDeployment-Datei (Soll-Zustand, Ausgabe von Deploy-GdapPimGroups.ps1).
    Je Rolle werden roleName, roleTemplateId, eamTierLevelTagValue und
    roleAssignableSecurityGroupObjectId erwartet.

.PARAMETER TemplateDirectory
    Pflicht. Vorhandenes Verzeichnis, in das je erstelltem, aktualisiertem oder geleertem Template die
    Graph-Antwort als <Templatename>.json geschrieben wird; gleichnamige Dateien werden überschrieben.

.PARAMETER TenantGroup
    Optional (Standard: Bnk). Kennung der Tenant-Gruppe (z. B. "Atr"); Bestandteil des Template-Namens
    und Auswahlkriterium der verwalteten Templates.

.PARAMETER NewTemplateDescription
    Optional. Beschreibung für neu angelegte Templates; bestehende Beschreibungen bleiben erhalten.

.PARAMETER NonInteractive
    Optional. Verhindert die interaktive Anmeldung: Ohne passende vorhandene Graph-Sitzung bricht das
    Skript ab.

.PARAMETER LogPath
    Optional. Pfad einer Logdatei (UTF-8, wird fortgeschrieben); das Verzeichnis muss existieren.
    Ohne Angabe erfolgt nur die Konsolenausgabe.

.EXAMPLE
    $params = @{
        TenantFqdn            = 'master001.onmicrosoft.com'
        CurrentDeploymentPath = '.\gdap\master001.onmicrosoft.com\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json'
        TemplateDirectory     = '.\governanceTemplates\master001.onmicrosoft.com'
        TenantGroup           = 'Bnk'
    }
    .\governanceTemplates\New-GovernancePolicyTemplate.ps1 @params

    Gleicht die Templates des Governance Tenants mit dem Current Deployment ab.

.EXAMPLE
    .\governanceTemplates\New-GovernancePolicyTemplate.ps1 @params -WhatIf

    Zeigt mit den Parametern des ersten Beispiels die geplanten Änderungen an, ohne in Microsoft Graph
    oder in Dateien zu schreiben.

.INPUTS
    Keine Pipeline-Eingabe.

.OUTPUTS
    Keine Pipeline-Ausgabe. Das Skript schreibt Konsolenmeldungen, optional eine Logdatei (-LogPath) und
    je erstelltem, aktualisiertem oder geleertem Template die Datei <TemplateDirectory>\<Templatename>.json
    (Graph-Antwort). Fehler beenden das Skript mit einer Ausnahme.

.NOTES
    Voraussetzungen:
      - PowerShell 7.2 oder neuer und das Modul Microsoft.Graph.Authentication.
      - Delegierte Anmeldung im Governance Tenant mit der Berechtigung
        TenantGovernance-PolicyTemplate.ReadWrite.All (keine App-Registrierung, kein Secret).
      - Die Gruppen müssen existieren: Deploy-GdapPimGroups.ps1 trägt ihre Object ID in das
        Current Deployment ein.

    Grenzen:
      - Das Skript nutzt die Beta-API von Microsoft Graph; deren Antworten enthielten die Header
        deprecation (2026-09-03) und sunset (2028-09-03).
      - Je Template sind höchstens zehn Rollen vorgesehen (Vorgabe; nicht gegen die Plattform getestet).
      - Templates werden nie gelöscht, sondern geleert und wiederverwendet.
      - Bei -WhatIf entstehen weder Graph-Änderungen noch Template-Dateien; Lesezugriffe, eine ggf.
        nötige Anmeldung und die Logdatei bleiben.
      - -NonInteractive verhindert nur die interaktive Anmeldung und ersetzt keine unbeaufsichtigte
        Authentifizierung.

    Sicherheit:
      - Das Skript speichert und protokolliert weder Tokens noch Geheimnisse; der Anmeldekontext gilt
        nur für den aktuellen Prozess (ContextScope 'Process').
      - Außer Microsoft Graph wird nur der öffentliche Metadatenendpunkt von login.microsoftonline.com
        abgefragt (FQDN zu Tenant-ID, ohne Anmeldedaten).
      - Logdatei und JSON-Kopien enthalten Template-Namen, Pfade und Object IDs.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $TenantFqdn,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $CurrentDeploymentPath,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string] $TemplateDirectory,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $TenantGroup = 'Bnk',

    [Parameter()]
    [string] $NewTemplateDescription = '',

    [Parameter()]
    [switch] $NonInteractive,

    [Parameter()]
    [string] $LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Beta-API: Der v1.0-POST schlug im Demo-Tenant (Germany West Central) mit einem Validierungsfehler fehl.
$graphBase = 'https://graph.microsoft.com/beta'
$templatesEndpoint = "$graphBase/directory/tenantGovernance/governancePolicyTemplates"

# Obergrenze je Template (Vorgabe); gezählt werden Rollen, nicht Zuweisungen (konservativ).
$maxAssignmentsPerTemplate = 10

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

$script:LogFilePath = $null

function Initialize-LogFile {
    <#
    .SYNOPSIS
        Übernimmt -LogPath als Logdatei (Verzeichnis muss existieren); ohne Angabe nur Konsolenausgabe.
    #>
    param(
        [string] $RequestedPath
    )

    if ([string]::IsNullOrWhiteSpace($RequestedPath)) {
        return
    }

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $RequestedPath
    )

    $directory = [System.IO.Path]::GetDirectoryName($fullPath)

    if (-not [System.IO.Directory]::Exists($directory)) {
        throw "Das Verzeichnis für die Logdatei existiert nicht: $directory"
    }

    $script:LogFilePath = $fullPath
}

function Write-Log {
    <#
    .SYNOPSIS
        Schreibt eine Meldung auf die Konsole und, falls aktiviert, mit UTC-Zeitstempel in die Logdatei.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO'
    )

    $timestamp = [DateTime]::UtcNow.ToString('o')
    $line = "[$timestamp] [$Level] $Message"

    if ($Level -eq 'ERROR') {
        Write-Error $Message
    }
    elseif ($Level -eq 'WARN') {
        Write-Warning $Message
    }
    else {
        Write-Host $Message
    }

    if ($script:LogFilePath) {
        # Die Logdatei wird auch bei -WhatIf geschrieben.
        Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8 -WhatIf:$false
    }
}

# ---------------------------------------------------------------------------
# Authentifizierung
# ---------------------------------------------------------------------------

function Resolve-TenantId {
    <#
    .SYNOPSIS
        Liefert die Tenant-GUID zu einer Domäne; bei Fehlern $null.
    .DESCRIPTION
        Kein Graph-Aufruf: Abgefragt wird der öffentliche Metadatenendpunkt von login.microsoftonline.com
        ohne Anmeldung. Fehler, etwa ein blockierter Endpunkt, werden nicht gemeldet; die Sitzung wird
        dann nicht wiederverwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Tenant
    )

    if ($Tenant -match '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
        return $Tenant
    }

    try {
        $metadataUri = 'https://login.microsoftonline.com/{0}/v2.0/.well-known/openid-configuration' -f
            [uri]::EscapeDataString($Tenant)
        $metadata = Invoke-RestMethod -Uri $metadataUri -TimeoutSec 10 -ErrorAction Stop

        return ([uri] $metadata.issuer).Segments[1].Trim('/')
    }
    catch {
        return $null
    }
}

function Assert-GraphContext {
    <#
    .SYNOPSIS
        Stellt eine delegierte Graph-Sitzung mit den benötigten Berechtigungen sicher.
    .DESCRIPTION
        Eine vorhandene Sitzung wird wiederverwendet, wenn Tenant, Anmeldeart (delegiert) und Scopes passen.
        Andernfalls erfolgt eine interaktive Anmeldung; mit -ContextNonInteractive bricht die Funktion
        stattdessen ab. Der Anmeldekontext gilt nur für den aktuellen Prozess (ContextScope 'Process').
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ContextTenantFqdn,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [switch] $ContextNonInteractive
    )

    $context = Get-MgContext -ErrorAction SilentlyContinue

    $reusable = $false
    if ($null -ne $context) {
        # Get-MgContext liefert die Tenant-GUID, übergeben wird meist der FQDN.
        $contextTenant = [string] $context.TenantId
        $tenantMatches = $contextTenant -eq $ContextTenantFqdn -or
            $contextTenant -eq (Resolve-TenantId -Tenant $ContextTenantFqdn)
        $isDelegated = [string] $context.AuthType -eq 'Delegated'
        $missingScopes = @($RequiredScopes | Where-Object {
            $context.Scopes -notcontains $_
        })
        $scopesSatisfied = $missingScopes.Count -eq 0

        $reusable = $tenantMatches -and $isDelegated -and $scopesSatisfied

        if (-not $reusable) {
            Write-Verbose (
                "Sitzung nicht wiederverwendbar: Tenant passt=$tenantMatches, delegiert=$isDelegated, " +
                "fehlende Scopes=$($missingScopes -join ', ')"
            )
        }
    }

    if ($reusable) {
        return
    }

    if ($ContextNonInteractive) {
        throw (
            'Es ist keine gültige delegierte Graph-Sitzung vorhanden, die alle ' +
            "benötigten Berechtigungen abdeckt ($($RequiredScopes -join ', ')). " +
            'Führen Sie das Skript interaktiv aus, um sich zu authentifizieren.'
        )
    }

    Write-Host (
        'Keine aktive Microsoft-Graph-Sitzung gefunden oder die Sitzung deckt ' +
        "nicht alle benötigten Berechtigungen ab. Benötigt: $($RequiredScopes -join ', '). " +
        'Verbinde mit Microsoft Graph...'
    )

    $connectParameters = @{
        TenantId     = $ContextTenantFqdn
        Scopes       = $RequiredScopes
        ContextScope = 'Process'
        NoWelcome    = $true
        ErrorAction  = 'Stop'
    }

    $null = Connect-MgGraph @connectParameters
}

function Invoke-Graph {
    <#
    .SYNOPSIS
        Führt eine Graph-Anfrage aus (einzige Stelle mit Invoke-MgGraphRequest).
    .DESCRIPTION
        Wiederholt bei Drosselung (HTTP 429) und bei Gruppen, die dem Governance-Dienst kurz nach dem
        Anlegen noch unbekannt sind (HTTP 400 "Group <id> does not exist"): höchstens 7 Versuche,
        Wartezeit 4, 8, 16, danach 30 Sekunden; Retry-After wird nicht ausgewertet. Andere Fehler
        werden sofort weitergegeben.
    .PARAMETER Body
        Optional. Wird mit ConvertTo-Json (Tiefe 30) als application/json gesendet.
    .OUTPUTS
        PSObject. Die deserialisierte Graph-Antwort.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body
    )

    $requestParameters = @{
        Method      = $Method
        Uri         = $Uri
        OutputType  = 'PSObject'
        ErrorAction = 'Stop'
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress
        $requestParameters.ContentType = 'application/json'
    }

    $maximumAttempts = 7

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        try {
            return Invoke-MgGraphRequest @requestParameters
        }
        catch {
            $errorText = $_.Exception.Message

            if ($_.ErrorDetails) {
                $errorText += ' ' + $_.ErrorDetails.Message
            }

            $throttled = $errorText -match '(?i)\b429\b|TooManyRequests'
            # Frisch angelegte Gruppen sind dem Governance-Dienst erst nach einiger Zeit bekannt.
            $groupNotReplicated = $errorText -match '(?i)Group\s+[0-9a-f-]{36}\s+does not exist'

            if ($attempt -eq $maximumAttempts -or -not ($throttled -or $groupNotReplicated)) {
                throw
            }

            $delay = [int] [Math]::Min(30, [Math]::Pow(2, $attempt + 1))
            $reason = if ($groupNotReplicated) {
                'Eine neu angelegte Gruppe ist noch nicht repliziert'
            }
            else {
                'Graph-Drosselung erkannt'
            }
            Write-Log -Level WARN -Message "$reason. Erneuter Versuch in $delay Sekunden ($attempt/$($maximumAttempts - 1))."
            Start-Sleep -Seconds $delay
        }
    }
}

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

function Get-TemplateTierFromName {
    <#
    .SYNOPSIS
        Liefert das Tier aus Namen der Form '<TenantGroup>-Tier<n>...' (z. B. 'Bnk-Tier0-01' oder Altname
        'Bnk-Tier0-Global'); bei anderen Namen $null, das Template wird dann nicht verwaltet.
        Die TenantGroup stammt aus dem gleichnamigen Skriptparameter.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $DisplayName
    )

    $pattern = '^{0}-Tier(\d+)(?:-.*)?$' -f [regex]::Escape($TenantGroup)

    if ($DisplayName -match $pattern) {
        return [int] $Matches[1]
    }

    return $null
}

function Get-TemplatePart {
    <#
    .SYNOPSIS
        Liest die Teilnummer aus dem Namen ('Bnk-Tier0-01' ergibt 1); bei Altnamen ohne Nummer $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $DisplayName
    )

    if ($DisplayName -match '(?i)Tier\d+-(\d+)$') {
        return [int] $Matches[1]
    }

    return $null
}

function New-TemplateDisplayName {
    <#
    .SYNOPSIS
        Bildet den Template-Namen '<TenantGroup>-Tier<n>-<nn>' (z. B. 'Bnk-Tier0-01').
        Die TenantGroup stammt aus dem gleichnamigen Skriptparameter.
    #>
    param(
        [Parameter(Mandatory)]
        [int] $Tier,

        [Parameter(Mandatory)]
        [int] $Part
    )

    return '{0}-Tier{1}-{2:D2}' -f $TenantGroup, $Tier, $Part
}

function Save-TemplateFile {
    <#
    .SYNOPSIS
        Schreibt eine Datei atomar (UTF-8 ohne BOM): zuerst in eine Temp-Datei im Zielverzeichnis,
        dann Move mit Überschreiben.
    .DESCRIPTION
        Kurze Sperren der Zieldatei (z. B. durch Virenscanner oder Indexer) werden mit bis zu fünf
        Versuchen abgefangen; andere Fehler werden sofort weitergegeben.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $Content
    )

    $directory = [System.IO.Path]::GetDirectoryName($Path)
    $encoding = [System.Text.UTF8Encoding]::new($false)
    $maximumAttempts = 5

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        $temporaryPath = Join-Path $directory ('.gov-template-' + [Guid]::NewGuid().ToString('N') + '.tmp')

        try {
            [System.IO.File]::WriteAllText($temporaryPath, $Content, $encoding)
            [System.IO.File]::Move($temporaryPath, $Path, $true)
            return
        }
        catch {
            # .NET-Methodenaufrufe liefern die eigentliche Ausnahme als InnerException.
            $cause = if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }
            $transient = ($cause -is [System.IO.IOException]) -or ($cause -is [System.UnauthorizedAccessException])

            if (-not $transient -or $attempt -eq $maximumAttempts) {
                throw
            }

            Start-Sleep -Milliseconds (200 * $attempt)
        }
        finally {
            if ([System.IO.File]::Exists($temporaryPath)) {
                [System.IO.File]::Delete($temporaryPath)
            }
        }
    }
}

function ConvertTo-RoleAssignments {
    <#
    .SYNOPSIS
        Baut die delegatedAdministrationRoleAssignments-Struktur aus einer flachen Rollenliste auf.
    .DESCRIPTION
        Rollen werden nach der Object ID der role-assignable Gruppe zusammengeführt: Jede Gruppe wird
        genau ein Eintrag mit allen ihr zugeordneten Rollen.
        Für den Graph-Aufruf gilt:
          - 'group' ist eine Navigation Property und wird als 'group@odata.bind' (Referenz auf die
            Gruppe) angegeben, nicht als verschachteltes Objekt.
          - 'groupDisplayName' ist schreibgeschützt und wird nicht gesendet (der Server befüllt ihn).
    .OUTPUTS
        List[object]; ohne Rollen eine leere Liste.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Roles
    )

    $assignments = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in ($Roles | Group-Object -Property roleAssignableSecurityGroupObjectId)) {
        $first = $entry.Group | Select-Object -First 1

        $roleTemplates = @(
            $entry.Group |
                Sort-Object -Property roleTemplateId |
                ForEach-Object {
                    [ordered]@{
                        id   = [string] $_.roleTemplateId
                        name = [string] $_.roleName
                    }
                }
        )

        $groupId = [string] $first.roleAssignableSecurityGroupObjectId

        $assignments.Add([ordered]@{
            roleTemplates      = $roleTemplates
            'group@odata.bind' = "https://graph.microsoft.com/v1.0/groups/$groupId"
        })
    }

    # Das Komma verhindert, dass PowerShell eine leere Liste zu $null entpackt.
    return ,$assignments
}

function Get-AssignmentSignature {
    <#
    .SYNOPSIS
        Erzeugt eine kanonische Signatur der Rollenzuweisungen eines Templates.
    .DESCRIPTION
        Per String-Vergleich wird entschieden, ob ein Template unverändert ist (überspringen) oder
        aktualisiert werden muss. Die Signatur normalisiert sowohl die gewünschte Form
        ('group@odata.bind') als auch die von Graph gelieferte Form ('group.id') und umfasst
        Gruppen-ID, roleTemplateId und Rollenname.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Assignments
    )

    if ($null -eq $Assignments -or $Assignments.Count -eq 0) {
        return ''
    }

    $lines = @(
        @($Assignments) | ForEach-Object {
            $assignment = $_

            # Soll-Elemente sind Dictionaries (PSObject.Properties blendet Keys aus), Graph-Elemente sind Objekte.
            if ($assignment -is [System.Collections.IDictionary]) {
                $groupId = ([string] $assignment['group@odata.bind'] -split '/')[-1]
            }
            else {
                $groupProperty = $assignment.PSObject.Properties['group']
                $groupId = if ($groupProperty -and $groupProperty.Value) {
                    [string] $groupProperty.Value.id
                }
                else {
                    ''
                }
            }

            # Erst projizieren, dann sortieren: Sort-Object -Property findet bei Dictionaries keine Keys.
            $roles = @(
                $assignment.roleTemplates |
                    ForEach-Object { '{0}|{1}' -f $_.id, $_.name } |
                    Sort-Object
            )

            '{0}|{1}' -f $groupId, ($roles -join ';')
        }
    )

    return ($lines | Sort-Object) -join "`n"
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

# Ablauf: Sitzung sicherstellen, Soll lesen und prüfen, Ist lesen, je Tier planen und abgleichen, zusammenfassen.

$requiredScopes = @('TenantGovernance-PolicyTemplate.ReadWrite.All')

Initialize-LogFile -RequestedPath $LogPath

$authParameters = @{
    ContextTenantFqdn     = $TenantFqdn
    RequiredScopes        = $requiredScopes
    ContextNonInteractive = $NonInteractive
}

Assert-GraphContext @authParameters

# Soll-Zustand: aktuelle GDAP-Rollen einlesen.
$deployment = @(
    Get-Content -LiteralPath $CurrentDeploymentPath -Raw |
        ConvertFrom-Json -ErrorAction Stop
)

if ($deployment.Count -eq 0) {
    throw 'Das Current Deployment enthält keine Rollen.'
}

# Ungültige Einträge vor jeder Änderung abbrechen (ein leerer Tier-Wert würde sonst als 0 gelesen).
$inputErrors = [System.Collections.Generic.List[string]]::new()

foreach ($role in $deployment) {
    $label = [string] $role.roleName

    if ("$($role.eamTierLevelTagValue)" -notmatch '^\d+$') {
        $inputErrors.Add("${label}: eamTierLevelTagValue fehlt oder ist keine Zahl")
    }

    if ([string]::IsNullOrWhiteSpace([string] $role.roleTemplateId)) {
        $inputErrors.Add("${label}: roleTemplateId fehlt")
    }

    if ([string]::IsNullOrWhiteSpace([string] $role.roleAssignableSecurityGroupObjectId)) {
        $inputErrors.Add("${label}: roleAssignableSecurityGroupObjectId fehlt (Gruppe bereits deployed?)")
    }
}

foreach ($duplicate in ($deployment | Group-Object -Property roleTemplateId | Where-Object Count -gt 1)) {
    $inputErrors.Add("roleTemplateId $($duplicate.Name) kommt $($duplicate.Count)x vor")
}

if ($inputErrors.Count -gt 0) {
    throw ("Das Current Deployment ist ungültig:`n  " + ($inputErrors -join "`n  "))
}

# Rollen nach Tier gruppieren.
$desiredByTier = @{}

foreach ($role in $deployment) {
    $tier = [int] $role.eamTierLevelTagValue

    if (-not $desiredByTier.ContainsKey($tier)) {
        $desiredByTier[$tier] = [System.Collections.Generic.List[object]]::new()
    }
    $desiredByTier[$tier].Add($role)
}

# Ist-Zustand: alle Templates aus Microsoft Graph; verwaltet werden nur '<TenantGroup>-Tier<n>...'.
$existingTemplates = @()
$unmanagedNames = [System.Collections.Generic.List[string]]::new()

$graphTemplates = [System.Collections.Generic.List[object]]::new()
$pageUri = $templatesEndpoint

while ($pageUri) {
    $page = Invoke-Graph -Method GET -Uri $pageUri

    foreach ($item in $page.value) {
        $graphTemplates.Add($item)
    }

    $nextLink = $page.PSObject.Properties['@odata.nextLink']
    $pageUri = if ($nextLink) { [string] $nextLink.Value } else { $null }
}

foreach ($template in $graphTemplates) {
    # Das System-Default-Template (id == "default") wird nicht verwaltet.
    if ([string] $template.id -eq 'default') {
        continue
    }

    $tier = Get-TemplateTierFromName -DisplayName ([string] $template.displayName)

    if ($null -eq $tier) {
        $unmanagedNames.Add([string] $template.displayName)
        continue
    }

    $existingTemplates += [pscustomobject]@{
        Data = $template
        Tier = $tier
    }
}

if ($unmanagedNames.Count -gt 0) {
    Write-Log -Level INFO -Message (
        "Nicht verwaltet (Name passt nicht zu '${TenantGroup}-Tier<n>...'): " +
        ($unmanagedNames -join ', ')
    )
}

# Tiers aus Soll und Bestand, damit auch ein entfallener Tier geleert wird.
$tierSet = [System.Collections.Generic.SortedSet[int]]::new()
foreach ($key in $desiredByTier.Keys) { [void] $tierSet.Add([int] $key) }
foreach ($existing in $existingTemplates) { [void] $tierSet.Add([int] $existing.Tier) }
$tiers = @($tierSet)

$summary = @{ Created = 0; Updated = 0; Cleared = 0; Unchanged = 0; Skipped = 0 }
$fileErrors = [System.Collections.Generic.List[string]]::new()

# Der Pfad wird absolut aufgelöst, damit die Dateien unabhängig vom Arbeitsverzeichnis des Prozesses landen.
$resolvedTemplateDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $TemplateDirectory
)

foreach ($tier in $tiers) {
    $desiredRoles = @()
    if ($desiredByTier.ContainsKey($tier)) {
        $desiredRoles = @($desiredByTier[$tier] | Sort-Object -Property roleTemplateId)
    }

    $desiredById = @{}
    foreach ($role in $desiredRoles) {
        $desiredById[[string] $role.roleTemplateId] = $role
    }

    $tierTemplates = @(
        $existingTemplates |
            Where-Object { $_.Tier -eq $tier } |
            Sort-Object -Property @{ Expression = { [string] $_.Data.displayName } }
    )

    # Durchlauf 1: bestehende Rollen bleiben in ihrem Template, nicht mehr gewünschte fallen heraus.
    $planned = [System.Collections.Generic.List[object]]::new()
    $placedIds = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($templateRef in $tierTemplates) {
        $plan = [pscustomobject]@{
            DisplayName = [string] $templateRef.Data.displayName
            Existing    = $templateRef.Data
            Roles       = [System.Collections.Generic.List[object]]::new()
        }

        foreach ($assignment in $templateRef.Data.delegatedAdministrationRoleAssignments) {
            foreach ($roleTemplate in $assignment.roleTemplates) {
                $roleId = [string] $roleTemplate.id

                if ($desiredById.ContainsKey($roleId) -and $placedIds.Add($roleId)) {
                    $plan.Roles.Add($desiredById[$roleId])
                }
            }
        }

        $planned.Add($plan)
    }

    # Durchlauf 2: neue Rollen per First-Fit, sonst neues Template mit der nächsten Teilnummer.
    foreach ($role in $desiredRoles) {
        if (-not $placedIds.Add([string] $role.roleTemplateId)) {
            continue
        }

        $target = $planned |
            Where-Object { $_.Roles.Count -lt $maxAssignmentsPerTemplate } |
            Select-Object -First 1

        if (-not $target) {
            $maxPart = 0

            foreach ($plan in $planned) {
                $part = Get-TemplatePart -DisplayName $plan.DisplayName
                if ($null -ne $part -and $part -gt $maxPart) {
                    $maxPart = $part
                }
            }

            $target = [pscustomobject]@{
                DisplayName = New-TemplateDisplayName -Tier $tier -Part ($maxPart + 1)
                Existing    = $null
                Roles       = [System.Collections.Generic.List[object]]::new()
            }
            $planned.Add($target)
        }

        $target.Roles.Add($role)
    }

    # Sicherheitsnetz: ein bestehendes Template darf nicht mehr als zehn Zuweisungen behalten.
    foreach ($plan in $planned) {
        if ($plan.Roles.Count -gt $maxAssignmentsPerTemplate) {
            throw (
                ("Template '{0}' würde {1} Rollenzuweisungen enthalten; erlaubt sind maximal {2}. " +
                'Bitte das Template manuell auf höchstens {2} Zuweisungen reduzieren.') -f
                $plan.DisplayName, $plan.Roles.Count, $maxAssignmentsPerTemplate
            )
        }
    }

    # Graph-Operationen für die geplanten Templates ausführen.
    foreach ($plan in $planned) {
        $assignments = ConvertTo-RoleAssignments -Roles $plan.Roles.ToArray()
        $signature = Get-AssignmentSignature -Assignments $assignments

        $existingData = $plan.Existing

        if ($null -ne $existingData) {
            $existingAssignments = $existingData.delegatedAdministrationRoleAssignments
            $existingSignature = Get-AssignmentSignature -Assignments $existingAssignments

            if ($existingSignature -eq $signature) {
                Write-Log -Message "Unverändert (übersprungen): $($plan.DisplayName)" -Level INFO
                $summary.Unchanged++
                continue
            }
        }

        # Request-Body: nur die beschreibbaren Felder; Graph-generierte Felder
        # (id, version, Zeitstempel) werden nicht gesetzt.
        #
        # 'multiTenantApplicationsToProvision' muss als JSON-Array gesendet werden, nie als null. Ein leeres
        # Array aus Funktion oder Pipeline entpackt PowerShell zu $null; eine List[object] bleibt ein Array.
        # Vorhandene Anwendungen des Templates werden unverändert zurückgesendet.
        $applications = [System.Collections.Generic.List[object]]::new()

        if ($null -ne $existingData -and $null -ne $existingData.multiTenantApplicationsToProvision) {
            foreach ($app in $existingData.multiTenantApplicationsToProvision) {
                $applications.Add($app)
            }
        }

        $description = if ($null -ne $existingData) {
            [string] $existingData.description
        }
        else {
            $NewTemplateDescription
        }

        $body = [ordered]@{
            displayName                            = $plan.DisplayName
            description                            = $description
            multiTenantApplicationsToProvision     = $applications
            delegatedAdministrationRoleAssignments = $assignments
        }

        $shouldCreate = $null -eq $existingData

        if ($shouldCreate) { $action = 'Template erstellen' }
        elseif ($plan.Roles.Count -eq 0) { $action = 'Zuweisungen leeren' }
        else { $action = 'Template aktualisieren' }

        if (-not $PSCmdlet.ShouldProcess($plan.DisplayName, $action)) {
            $summary.Skipped++
            continue
        }

        if ($shouldCreate) {
            Write-Log -Message "Erstelle Template: $($plan.DisplayName) ($($plan.Roles.Count) Rollen)" -Level INFO
            $result = Invoke-Graph -Method POST -Uri $templatesEndpoint -Body $body
            $summary.Created++
        }
        elseif ($plan.Roles.Count -eq 0) {
            Write-Log -Message "Leere Zuweisungen: $($plan.DisplayName) (keine Rolle mehr im Current Deployment)" -Level INFO
            $result = Invoke-Graph -Method PATCH -Uri "$templatesEndpoint/$([string] $existingData.id)" -Body $body
            $summary.Cleared++
        }
        else {
            Write-Log -Message "Aktualisiere Template: $($plan.DisplayName)" -Level INFO
            $result = Invoke-Graph -Method PATCH -Uri "$templatesEndpoint/$([string] $existingData.id)" -Body $body
            $summary.Updated++
        }

        # Graph-Antwort (mit id, version, Zeitstempeln) in die Template-Datei schreiben.
        # Die Graph-Änderung ist zu diesem Zeitpunkt bereits erfolgt: ein Dateifehler bricht
        # den Abgleich der übrigen Templates nicht ab, sondern wird am Ende gemeldet.
        $safeFileName = [regex]::Replace($plan.DisplayName, '[\\/:*?"<>|]', '_')
        $outputPath = Join-Path -Path $resolvedTemplateDirectory -ChildPath ($safeFileName + '.json')

        try {
            Save-TemplateFile -Path $outputPath -Content (ConvertTo-Json -InputObject $result -Depth 30)
            Write-Log -Message "Gespeichert: $outputPath" -Level INFO
        }
        catch {
            $fileErrors.Add("${outputPath}: $($_.Exception.Message)")
            Write-Log -Level WARN -Message (
                'Datei konnte nicht geschrieben werden (die Graph-Änderung ist erfolgt): ' +
                "$outputPath - $($_.Exception.Message)"
            )
        }
    }
}

$summaryParts = @(
    "$($summary.Created) erstellt"
    "$($summary.Updated) aktualisiert"
    "$($summary.Cleared) geleert"
    "$($summary.Unchanged) unverändert"
)

if ($summary.Skipped -gt 0) {
    $summaryParts += if ($WhatIfPreference) {
        "$($summary.Skipped) nur geplant (WhatIf)"
    }
    else {
        "$($summary.Skipped) nicht ausgeführt"
    }
}

Write-Log -Level INFO -Message ('Abgleich abgeschlossen: ' + ($summaryParts -join ', ') + '.')

if ($fileErrors.Count -gt 0) {
    throw (
        "Die Graph-Änderungen sind abgeschlossen, aber folgende Dateien konnten nicht geschrieben werden:`n  " +
        ($fileErrors -join "`n  ")
    )
}
