#Requires -Version 7.6

<#
.SYNOPSIS
    Reine Darstellungsschicht, Konsolenformatierung, Menüanzeige und Eingabeabfragen des Governance-Toolkits.

.DESCRIPTION
    Dieses Modul bündelt ausschließlich Präsentations- und Konsolen-Ein-/Ausgabefunktionen für alle Skripte des
    Governance Relationship Toolkits. Nur Write-Log schreibt auf die Konsole (Write-Host) und optional in die
    Klartext-Protokolldatei. Keine Funktion in Console.ps1 trifft fachliche Governance-Entscheidungen, verändert
    zurückgegebene Fachobjekte oder ruft Microsoft Graph auf.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Konsolenzustand, Symbole und Rahmenzeichen (als Codepunkte gespeichert)
# ---------------------------------------------------------------------------

$script:ConsoleIndent = 0
$script:DiagnosticOutput = $false
$script:BetaNoticeShown = $false
$script:SignInTotals = @{ Master = 0; Member = 0 }
$script:DeclinedTerminations = @{}
$script:GovernanceRequestConfirmationMode = ''
$script:PhasesRun = [System.Collections.Generic.List[string]]::new()

# Reihenfolge der Phasen für die Abschlusszeile eines Gesamtlaufs.
$script:SummaryPhaseNames = [ordered]@{
    ABGLEICH = 'Abgleich'
    REQUESTS = 'Requests'
    ANNAHME  = 'Annahme'
    BEENDEN  = 'Beenden'
}

$script:ConsoleWidth = 60
$script:ConsoleUnicodeHosts = @('ConsoleHost', 'Visual Studio Code Host')
$script:ConsoleDot = [string] [char] 0x00B7

# Statussymbole mit Unicode-Zeichen, ASCII-Rückfall, Log-Level und Konsolenfarbe.
$script:StatusSymbols = [ordered]@{
    Done    = [pscustomobject]@{ Unicode = [string] [char] 0x2714; Ascii = '[OK]'; Level = 'INFO'; Color = 'Green' }
    Failed  = [pscustomobject]@{ Unicode = [string] [char] 0x2716; Ascii = '[FEHLER]'; Level = 'ERROR'; Color = 'Red' }
    Warning = [pscustomobject]@{ Unicode = [string] [char] 0x25B2; Ascii = '[WARN]'; Level = 'WARN'; Color = 'Yellow' }
    Info    = [pscustomobject]@{ Unicode = [string] [char] 0x25CF; Ascii = '[INFO]'; Level = 'INFO'; Color = 'Cyan' }
    Action  = [pscustomobject]@{ Unicode = [string] [char] 0x2192; Ascii = '[>]'; Level = 'INFO'; Color = 'Cyan' }
    Wait    = [pscustomobject]@{ Unicode = '?'; Ascii = '[?]'; Level = 'INFO'; Color = 'Magenta' }
}

# Rahmen- und Bannerzeichen für Unicode-fähige Terminals sowie reiner ASCII-Rückfall.
$script:ConsoleGlyphs = @{
    Unicode = @{
        BannerStart = [string] [char] 0x2554
        BannerLine  = [string] [char] 0x2550
        BoxTop      = [string] [char] 0x250C
        BoxBottom   = [string] [char] 0x2514
        BoxLine     = [string] [char] 0x2500
        BoxSide     = [string] [char] 0x2502
        Rule        = [string] [char] 0x2500
    }
    Ascii   = @{
        BannerStart = '+'
        BannerLine  = '='
        BoxTop      = '+'
        BoxBottom   = '+'
        BoxLine     = '-'
        BoxSide     = '|'
        Rule        = '-'
    }
}

# ---------------------------------------------------------------------------
# Zentrale Konsolen- und Protokollausgabe
# ---------------------------------------------------------------------------

function Write-Log {
    <#
    .SYNOPSIS
    Schreibt eine bereinigte Statusmeldung auf die Konsole und optional als UTC-Klartextzeile in die Logdatei.

    .DESCRIPTION
    Write-Log ist die einzige Ausgabefunktion des gesamten Toolkits, die Write-Host oder Add-Content aufruft. Sie wird
    von sämtlichen Modulen und Operator-Skripten bei Operationen gegen Master001 und Member-Tenants genutzt, arbeitet
    selbst rein lokal ohne Microsoft-Graph-Aufruf und verändert weder den Tenant-Zustand noch zurückgegebene Objekte.
    Vor jeder Ausgabe entfernt Protect-SensitiveText etwaige Bearer- und JWT-Werte. Detailzeilen (-Detail) stehen immer
    in der Logdatei und erscheinen auf der Konsole nur bei aktivem Schalter -Diagnostic. Ein Schreibfehler der Logdatei
    wird als Warnung gemeldet, ohne den laufenden Fachvorgang abzubrechen.

    .PARAMETER Message
    Der fachliche Meldungstext für Konsole und Logdatei. Darf leer sein.

    .PARAMETER Level
    Die Protokollstufe in der Logdatei (INFO, WARN oder ERROR). Ohne Angabe leitet sie sich aus -Symbol ab, sonst INFO.

    .PARAMETER Symbol
    Optionales Statussymbol für die Konsole (Done, Failed, Warning, Info, Action oder Wait).

    .PARAMETER Indent
    Optionale Einrückungsstufe (0 bis 4); ohne Angabe gilt die aktuelle Abschnittseinrückung $script:ConsoleIndent.

    .PARAMETER Counter
    Optionaler Schrittzähler vor dem Meldungstext auf der Konsole, etwa Template 1 von 3.

    .PARAMETER Highlight
    Hebt die Konsolenzeile farblich hervor (schwarz auf gelb), insbesondere vor interaktiven Browser-Anmeldungen.

    .PARAMETER Detail
    Kennzeichnet eine Diagnosezeile, die auf der Konsole nur mit -Diagnostic angezeigt wird, aber stets im Log steht.

    .PARAMETER ConsoleLine
    Vorab erzeugte Konsolensegmente (New-ConsoleSegment) für Banner, Rahmen, Tabellen oder das Operator-Menü.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich auf den Host-Informationsstrom und optional in die Logdatei.

    .NOTES
    Steuert keine Fachlogik; Aufrufer dürfen Rückgabewerte niemals von Konsolenausgaben abhängig machen.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO',

        [ValidateSet('Done', 'Failed', 'Warning', 'Info', 'Action', 'Wait')]
        [string] $Symbol,

        [ValidateRange(0, 4)]
        [int] $Indent,

        [string] $Counter = '',

        [switch] $Highlight,

        [switch] $Detail,

        [object[]] $ConsoleLine
    )

    # Protokollstufe aus dem gewählten Statussymbol ableiten, sofern der Aufrufer kein explizites Level übergab.
    if (-not $PSBoundParameters.ContainsKey('Level') -and $PSBoundParameters.ContainsKey('Symbol')) {
        $Level = [string] $script:StatusSymbols[$Symbol].Level
    }

    # Meldung vor jeder Konsolen- oder Dateiausgabe von Tokenmustern bereinigen.
    $safeMessage = Protect-SensitiveText -Value $Message
    $timestamp = [DateTime]::UtcNow.ToString('o')
    $line = "[$timestamp] [$Level] $safeMessage"

    # Auf der Konsole ausgeben, sofern keine unterdrückte Detailzeile vorliegt.
    if (-not $Detail -or $script:DiagnosticOutput) {
        $style = Get-ConsoleStyle

        if ($PSBoundParameters.ContainsKey('ConsoleLine')) {
            $segments = @($ConsoleLine)
        }
        else {
            $symbolName = if ($PSBoundParameters.ContainsKey('Symbol')) {
                $Symbol
            }
            elseif ($Level -eq 'ERROR') {
                'Failed'
            }
            elseif ($Level -eq 'WARN') {
                'Warning'
            }
            else {
                ''
            }
            $lineIndent = if ($PSBoundParameters.ContainsKey('Indent')) { $Indent } else { $script:ConsoleIndent }
            $lineParameters = @{
                Text    = $safeMessage
                Style   = $style
                Symbol  = $symbolName
                Level   = $Level
                Indent  = $lineIndent
                Counter = $Counter
            }
            $segments = @(Get-ConsoleLine @lineParameters -Highlight:$Highlight -Dim:$Detail)
        }

        $last = $segments.Count - 1

        for ($position = 0; $position -le $last; $position++) {
            $segment = $segments[$position]
            $hostParameters = @{
                Object    = (Protect-SensitiveText -Value $segment.Text)
                NoNewline = ($position -lt $last)
            }

            if ($style.Color) {
                if ($segment.Color) {
                    $hostParameters.ForegroundColor = [string] $segment.Color
                }

                if ($segment.Background) {
                    $hostParameters.BackgroundColor = [string] $segment.Background
                }
            }

            Write-Host @hostParameters
        }
    }

    if (-not $script:LogFilePath) {
        return
    }

    # Klartextzeile unabhängig von -WhatIf in UTF-8 an die Logdatei anhängen.
    try {
        Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8 -WhatIf:$false
    }
    catch {
        Write-Warning "Die Logdatei konnte nicht geschrieben werden: $($_.Exception.Message)"
    }
}

function New-ConsoleSegment {
    <#
    .SYNOPSIS
    Erzeugt ein einzelnes Textsegment mit optionaler Vorder- und Hintergrundfarbe für die Konsolenausgabe.

    .DESCRIPTION
    Diese reine Hilfsfunktion baut die Bausteine auf, aus denen Banner, Rahmen, Tabellen und Statuszeilen in Console.ps1
    zusammengesetzt werden. Sie wird ausschließlich von Darstellungsfunktionen aufgerufen, hat keinen Bezug zu
    Master001 oder einem Member-Tenant, verändert keinen Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER Text
    Der darzustellende Textabschnitt des Segments.

    .PARAMETER Color
    Optionaler Name der Konsolen-Vordergrundfarbe (z. B. Cyan, Green, Yellow, Red, DarkGray).

    .PARAMETER Background
    Optionaler Name der Konsolen-Hintergrundfarbe (z. B. Yellow).

    .OUTPUTS
    PSCustomObject mit den Eigenschaften Text, Color und Background.

    .NOTES
    Farben werden erst in Write-Log angewendet, wenn Get-ConsoleStyle die Farbausgabe freigibt.
    #>
    param(
        [AllowEmptyString()]
        [string] $Text = '',

        [string] $Color = '',

        [string] $Background = ''
    )

    return [pscustomobject]@{ Text = $Text; Color = $Color; Background = $Background }
}

function Get-ConsoleStyle {
    <#
    .SYNOPSIS
    Ermittelt anhand von Host, Umleitung, NO_COLOR und Kodierung, ob Farben und Unicode-Zeichen verwendet werden.

    .DESCRIPTION
    Diese reine Berechnungsfunktion entscheidet für jede Konsolenausgabe im Toolkit, ob farbige Unicode-Symbole oder
    der barrierefreie ASCII-Rückfall ([OK] [FEHLER] [WARN] [INFO] [>] [?]) genutzt werden. Sie wird von Write-Log,
    Write-Phase, Write-RunSummary und Rahmenfunktionen aufgerufen, arbeitet ohne Tenant-Kontext und ohne
    Microsoft-Graph-Aufruf und verändert keinen Zustand. Bei gesetztem NO_COLOR, umgeleiteter Ausgabe, TERM=dumb oder
    nicht unterstütztem Host liefert sie zuverlässig den ASCII-Modus.

    .PARAMETER OutputRedirected
    Optionaler Prüfwert für umgeleitete Konsolenausgabe (Standard: [Console]::IsOutputRedirected).

    .PARAMETER NoColor
    Optionaler Wert der Umgebungsvariable NO_COLOR (Standard: $env:NO_COLOR).

    .PARAMETER Term
    Optionaler Wert der Umgebungsvariable TERM (Standard: $env:TERM).

    .PARAMETER HostName
    Optionaler Name des PowerShell-Hosts (Standard: $Host.Name).

    .PARAMETER WindowsHost
    Optionales Kennzeichen für ein Windows-System (Standard: $IsWindows).

    .PARAMETER Encoding
    Optionale Ausgabekodierung der Konsole (Standard: [Console]::OutputEncoding).

    .OUTPUTS
    PSCustomObject mit Color (bool), Unicode (bool) und Reason (string).

    .NOTES
    Die optionalen Parameter ermöglichen deterministische Offline-Tests aller Terminal-Umgebungen ohne Subprozess.
    #>
    param(
        [bool] $OutputRedirected,

        [AllowEmptyString()]
        [string] $NoColor,

        [AllowEmptyString()]
        [string] $Term,

        [AllowEmptyString()]
        [string] $HostName,

        [bool] $WindowsHost,

        [AllowNull()]
        [System.Text.Encoding] $Encoding
    )

    # Laufzeitwerte des aktuellen Terminals nur dann abfragen, wenn kein expliziter Testwert übergeben wurde.
    if (-not $PSBoundParameters.ContainsKey('OutputRedirected')) {
        try { $OutputRedirected = [Console]::IsOutputRedirected } catch { $OutputRedirected = $true }
    }

    if (-not $PSBoundParameters.ContainsKey('NoColor')) {
        $NoColor = [string] $env:NO_COLOR
    }

    if (-not $PSBoundParameters.ContainsKey('Term')) {
        $Term = [string] $env:TERM
    }

    if (-not $PSBoundParameters.ContainsKey('HostName')) {
        $HostName = [string] $Host.Name
    }

    if (-not $PSBoundParameters.ContainsKey('WindowsHost')) {
        $WindowsHost = [bool] $IsWindows
    }

    if (-not $PSBoundParameters.ContainsKey('Encoding')) {
        try { $Encoding = [Console]::OutputEncoding } catch { $Encoding = $null }
    }

    # Farbausgabe abschalten, sobald NO_COLOR gesetzt, die Ausgabe umgeleitet oder das Terminal als dumb markiert ist.
    $reason = ''
    $color = $true

    if (-not [string]::IsNullOrEmpty($NoColor)) {
        $color = $false
        $reason = 'NO_COLOR ist gesetzt'
    }
    elseif ($HostName -eq 'ConsoleHost' -and $OutputRedirected) {
        $color = $false
        $reason = 'die Ausgabe ist umgeleitet'
    }
    elseif ($Term -eq 'dumb') {
        $color = $false
        $reason = 'TERM ist dumb'
    }

    # Unicode-Zeichen nur aktivieren, wenn Farben aktiv sind und Host sowie Ausgabekodierung alle Zeichen abbilden.
    $unicode = $false

    if ($color) {
        $probe = (@($script:StatusSymbols.Values | ForEach-Object { $_.Unicode }) + @($script:ConsoleGlyphs.Unicode.Values)) -join ''

        if ($script:ConsoleUnicodeHosts -notcontains $HostName) {
            $reason = "der Host '$HostName' stellt die Zeichen nicht sicher dar"
        }
        elseif (-not $WindowsHost -and $null -ne $Encoding -and $Encoding.GetString($Encoding.GetBytes($probe)) -ne $probe) {
            $reason = 'die Ausgabekodierung bildet die Zeichen nicht ab'
        }
        else {
            $unicode = $true
        }
    }

    return [pscustomobject]@{ Color = $color; Unicode = $unicode; Reason = $reason }
}

function Get-ConsoleLine {
    <#
    .SYNOPSIS
    Setzt eine einzelne Statuszeile aus Einrückung, Statussymbol, optionalem Zähler und Meldungstext zusammen.

    .DESCRIPTION
    Diese reine Formatierungsfunktion erzeugt die Farbsegmente einer regulären Meldungszeile für Write-Log. Sie wird
    bei sämtlichen Ausgaben für Master001- und Member-Operationen aufgerufen, arbeitet rein im Arbeitsspeicher ohne
    Microsoft-Graph-Aufruf und verändert keinen Zustand. Im ASCII-Modus reserviert sie acht Zeichen für das Kürzel
    (Breite von [FEHLER]), damit Folgetexte bündig ausgerichtet bleiben.

    .PARAMETER Text
    Der bereits bereinigte Meldungstext.

    .PARAMETER Style
    Das Stilobjekt aus Get-ConsoleStyle.

    .PARAMETER Symbol
    Optionaler Schlüssel aus $script:StatusSymbols.

    .PARAMETER Level
    Protokollstufe (INFO, WARN oder ERROR) zur Steuerung der Textfarbe.

    .PARAMETER Indent
    Einrückungsstufe (2 Basiszeichen plus 2 Zeichen je Stufe).

    .PARAMETER Counter
    Optionaler Schrittzähler vor dem Meldungstext.

    .PARAMETER Highlight
    Schaltet auf hervorgehobene Darstellung (schwarz auf gelb) um.

    .PARAMETER Dim
    Schaltet auf gedämpfte Darstellung (DarkGray) für Diagnosezeilen um.

    .OUTPUTS
    System.Object[]. Array von Konsolensegmenten aus New-ConsoleSegment.

    .NOTES
    Keine Seiteneffekte; gibt ausschließlich darstellbare Segmente zurück.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,

        [Parameter(Mandatory)]
        [object] $Style,

        [string] $Symbol = '',

        [string] $Level = 'INFO',

        [int] $Indent = 0,

        [string] $Counter = '',

        [switch] $Highlight,

        [switch] $Dim
    )

    # Symboltext und Grundfarbe anhand des aktiven Konsolenstils bestimmen.
    $symbolText = ''
    $symbolColor = ''

    if ($Symbol) {
        $entry = $script:StatusSymbols[$Symbol]
        $symbolText = if ($Style.Unicode) { [string] $entry.Unicode } else { [string] $entry.Ascii }
        $symbolColor = [string] $entry.Color
    }

    $cellWidth = if ($Style.Unicode) { 1 } else { 8 }
    $textColor = switch ($Level) {
        'ERROR' { 'Red' }
        'WARN' { 'Yellow' }
        default { '' }
    }
    $cellColor = $symbolColor
    $counterColor = 'Cyan'
    $background = ''

    if ($Highlight) {
        $cellColor = 'Black'
        $textColor = 'Black'
        $counterColor = 'Black'
        $background = 'Yellow'
    }
    elseif ($Dim) {
        $cellColor = 'DarkGray'
        $textColor = 'DarkGray'
        $counterColor = 'DarkGray'
    }

    # Segmente in fester Reihenfolge (Einrückung, Symbolspalte, Trenner, Zähler, Meldung) aufbauen.
    $segments = [System.Collections.Generic.List[object]]::new()
    $segments.Add((New-ConsoleSegment -Text (' ' * (2 + 2 * $Indent))))
    $segments.Add((New-ConsoleSegment -Text $symbolText.PadRight($cellWidth) -Color $cellColor -Background $background))
    $segments.Add((New-ConsoleSegment -Text ' ' -Background $background))

    if ($Counter) {
        $segments.Add((New-ConsoleSegment -Text "$Counter $($script:ConsoleDot) " -Color $counterColor -Background $background))
    }

    $segments.Add((New-ConsoleSegment -Text $Text -Color $textColor -Background $background))

    return $segments.ToArray()
}

function Get-BannerLine {
    <#
    .SYNOPSIS
    Erzeugt die Konsolen- und Klartextdarstellung eines Phasen- oder Schrittbanners fester Breite.

    .DESCRIPTION
    Diese reine Berechnungsfunktion baut Abschnittsüberschriften (z. B. VORBEREITUNG, PHASE 1, ABGLEICH, BEENDEN) für
    Write-Phase auf. Sie arbeitet ohne Bezug zu Master001 oder einem Member-Tenant im Speicher, verändert keinen
    Zustand und ruft Microsoft Graph nicht auf. Für die Logdatei liefert sie eine reine ASCII-Markierung, für die
    Konsole ein farbiges Bannersegment.

    .PARAMETER Title
    Der anzuzeigende Titel des Abschnitts oder Schritts.

    .PARAMETER Style
    Das Stilobjekt aus Get-ConsoleStyle.

    .PARAMETER Padding
    Anzahl führender Leerzeichen vor dem Banner.

    .PARAMETER Step
    Erzeugt ein leichteres Unterbanner für Teilschritte innerhalb eines Members.

    .PARAMETER BlankBefore
    Fügt vor dem Banner auf der Konsole eine Leerzeile ein.

    .OUTPUTS
    PSCustomObject mit Plain (Text für die Logdatei) und Segment (Array von Konsolensegmenten).

    .NOTES
    Verwendet ausschließlich die Codepunkt-Zeichen aus $script:ConsoleGlyphs.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [object] $Style,

        [int] $Padding = 0,

        [switch] $Step,

        [switch] $BlankBefore
    )

    # Linienzeichen nach Unicode-/ASCII-Modus wählen und auf die Zielbreite auffüllen.
    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $lead = if ($Step) { $glyphs.BannerStart + $glyphs.BannerLine } else { $glyphs.BannerStart + $glyphs.BannerLine + $glyphs.BannerLine }
    $head = (' ' * $Padding) + $lead + ' ' + $Title + ' '
    $text = $head + ($glyphs.BannerLine * [Math]::Max(3, $script:ConsoleWidth - $head.Length))
    $marker = if ($Step) { '---' } else { '===' }
    $color = if ($Step) { 'DarkCyan' } else { 'Cyan' }
    $segments = [System.Collections.Generic.List[object]]::new()

    if ($BlankBefore) {
        $segments.Add((New-ConsoleSegment -Text ([Environment]::NewLine)))
    }

    $segments.Add((New-ConsoleSegment -Text $text -Color $color))

    return [pscustomobject]@{ Plain = "$marker $Title $marker"; Segment = $segments.ToArray() }
}

function Write-Phase {
    <#
    .SYNOPSIS
    Gibt ein Phasen-, Member- oder Schrittbanner aus und passt die Konsoleneinrückung des Abschnitts an.

    .DESCRIPTION
    Diese Darstellungsfunktion gliedert die Konsolen- und Protokollausgabe in den End-to-End- und Einzeloperationen
    (Master001-Vorbereitung, Template-Ermittlung, Member-Verarbeitung, Abgleich, Requests, Annahme, Prüfung, Beenden
    und Zusammenfassung). Sie ruft kein Microsoft Graph auf und verändert keine Fachobjekte, aktualisiert jedoch den
    reinen Darstellungszustand ($script:ConsoleIndent und $script:PhasesRun für die Zusammenfassungszeile).

    .PARAMETER Title
    Der Überschriftstext des Banners.

    .PARAMETER Kind
    Art des Abschnitts: Phase (Einrückung 0), Member (Einrückung 1) oder Step (behält die aktuelle Einrückung).

    .OUTPUTS
    Kein Rückgabewert. Schreibt das Banner über Write-Log.

    .NOTES
    Registriert ausgeführte Teilschritte (ABGLEICH, REQUESTS, ANNAHME, BEENDEN) in $script:PhasesRun.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [ValidateSet('Phase', 'Member', 'Step')]
        [string] $Kind = 'Phase'
    )

    # Bannersegmente erstellen und über die zentrale Ausgabefunktion protokollieren.
    $style = Get-ConsoleStyle
    $isStep = ($Kind -eq 'Step')
    $padding = if ($isStep) { 2 + 2 * $script:ConsoleIndent } else { 0 }
    $banner = Get-BannerLine -Title $Title -Style $style -Padding $padding -Step:$isStep -BlankBefore:(-not $isStep)

    Write-Log -Message $banner.Plain -ConsoleLine $banner.Segment

    # Bekannte Fachschritte für die abschließende Laufzusammenfassung vormerken und Einrückung setzen.
    $phaseName = $script:SummaryPhaseNames[$Title]

    if ($phaseName -and -not $script:PhasesRun.Contains($phaseName)) {
        $script:PhasesRun.Add($phaseName)
    }

    if ($Kind -eq 'Member') {
        $script:ConsoleIndent = 1
    }
    elseif ($Kind -eq 'Phase') {
        $script:ConsoleIndent = 0
    }
}

function Write-SignInNotice {
    <#
    .SYNOPSIS
    Zeigt vor dem Öffnen des Systembrowsers einen hervorgehobenen Anmeldehinweis mit Ziel-Tenant und Kontoart an.

    .DESCRIPTION
    Diese Darstellungsfunktion informiert den Operator unmittelbar vor Connect-GovernanceTenant oder einer zweiten
    Anmeldung (Update-GovernanceSessionToken), welches Konto im Browser für Master001 bzw. den Member-Tenant (lokales
    Member-Konto oder delegiertes Master-Konto per GDAP) zu wählen ist. Sie erläutert, ob die Sitzung neu ist oder denselben
    Tenant wiederverwendet. Ein Konto-Vorschlag wird ausschließlich innerhalb identischer Tenant-IDs genutzt; bei einem
    neuen Member erfolgt keine Übernahme. Die Funktion verändert keinen Tenant-Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER Session
    Das Sitzungsobjekt (Master oder Member) aus New-GovernanceSession.

    .PARAMETER Second
    Kennzeichnet eine zweite Anmeldung innerhalb derselben Sitzung nach einer PIM-Rollenaktivierung oder -Erneuerung.

    .PARAMETER Reason
    Optionaler Grund für die zweite Anmeldung, der dem Operator angezeigt wird.

    .OUTPUTS
    Kein Rückgabewert. Schreibt eine hervorgehobene Hinweiszeile über Write-Log.

    .NOTES
    Weist ausdrücklich darauf hin, dass das Browserfenster im Hintergrund geöffnet werden kann.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [switch] $Second,

        [string] $Reason = ''
    )

    # Hinweistext passend zu Erst- oder Zweitanmeldung sowie Master001- oder Member-Kontext zusammenstellen.
    $kind = [string] $Session.Kind
    $fqdn = [string] $Session.TenantFqdn
    $loginHint = [string] (Get-SafeProperty -InputObject $Session -Name 'LoginHint')
    $window = 'Das Anmeldefenster kann hinter anderen Fenstern liegen.'

    if ($Second) {
        $reasonText = if ($Reason) { "$Reason " } else { '' }
        $text = "Zweite Anmeldung am $kind ${fqdn}: ${reasonText}Bitte dasselbe Konto wie zuvor wählen ('$($Session.Account)'). $window"
    }
    elseif ($kind -eq 'Master') {
        $text = "Anmeldung am Master ${fqdn}: Bitte das Konto des Master-Tenants wählen. $window"
    }
    elseif ([string] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationContextState') -eq 'Reused') {
        $text = (
            "Anmeldung am Member ${fqdn}: Für genau diesen Tenant ist '${loginHint}' bekannt. Ein lokales Member-Konto " +
            "oder ein autorisiertes Master/GDAP-Konto ist zulässig; das Konto bleibt tenantgebunden. $window"
        )
    }
    else {
        $text = (
            "Anmeldung am Member ${fqdn}: Bitte ein für diesen Member autorisiertes Konto auswählen. Zulässig sind ein " +
            'lokales Member-Konto oder ein autorisiertes Master/GDAP-Konto. Ein Konto eines anderen Members wird ' +
            "nicht automatisch übernommen; die Kontoauswahl wird für diesen neuen Tenant explizit geöffnet. $window"
        )
    }

    Write-Log -Message $text -Symbol Wait -Highlight
}

function Read-GovernanceRolePropagationDecision {
        <#
        .SYNOPSIS
        Liest nach erfolgreicher PIM-Aktivierung die bewusste W/R/A-Entscheidung zur Token-Neuausstellung.

        .DESCRIPTION
        Diese reine Konsolen- und Eingabefunktion erscheint nur, wenn Tenant, Konto, Scopes und PIM-Aktivierungszeitfenster
        bereits gültig sind, die erwartete Rollentemplate-ID aber noch im wids-Claim des neu ausgestellten Tokens fehlt.
        W wartet zehn Sekunden außerhalb dieser Funktion im Authentifizierungspfad, R fordert das Token sofort erneut an
        und A bricht ausschließlich den aktuellen Member als fachlich ausstehend ab. Die Funktion öffnet selbst kein
        Browserfenster, ruft Microsoft Graph nicht auf und verändert keinen Token.

        .PARAMETER RoleEntry
        Erwarteter Rolleneintrag mit Anzeigename und RoleDefinitionId.

        .PARAMETER TenantFqdn
        FQDN des unveränderten Ziel-Tenants.

        .PARAMETER Account
        Erwarteter UPN, der für alle Tokenversuche gleich bleiben muss.

        .PARAMETER ActivationStartUtc
        Start der erfolgreichen PIM-Aktivierung in UTC.

        .PARAMETER ActivationEndUtc
        Ende der erfolgreichen PIM-Aktivierung in UTC.

        .PARAMETER Attempt
        Nummer des gerade fehlgeschlagenen, bereits ausgestellten Tokenversuchs.

        .PARAMETER MaximumAttempts
        Maximal erlaubte Anzahl frisch angeforderter Tokens.

        .PARAMETER HostUi
        Optionale Host-UI für deterministische Offline-Pester-Tests.

        .OUTPUTS
        System.String. Wait, Retry oder Abort.

        .NOTES
        Die Tasten sind absichtlich eindeutig. Mehrfache Browserfenster werden niemals automatisch oder ohne diese
        Operatorinformation geöffnet.
        #>
        param(
            [Parameter(Mandatory)]
            [object] $RoleEntry,

            [Parameter(Mandatory)]
            [string] $TenantFqdn,

            [Parameter(Mandatory)]
            [string] $Account,

            [AllowNull()]
            [object] $ActivationStartUtc = $null,

            [AllowNull()]
            [object] $ActivationEndUtc = $null,

            [Parameter(Mandatory)]
            [ValidateRange(1, 3)]
            [int] $Attempt,

            [Parameter(Mandatory)]
            [ValidateRange(1, 3)]
            [int] $MaximumAttempts,

            [AllowNull()]
            [object] $HostUi = $null
        )

        $roleText = [string] $RoleEntry.RoleName
        $startText = if ($null -eq $ActivationStartUtc) { 'unbekannt' } else { ([DateTime] $ActivationStartUtc).ToLocalTime().ToString('dd.MM.yyyy HH:mm:ss') }
        $endText = if ($null -eq $ActivationEndUtc) { 'unbekannt' } else { ([DateTime] $ActivationEndUtc).ToLocalTime().ToString('dd.MM.yyyy HH:mm:ss') }
        $lines = @(
            ''
            'Die PIM-Rolle „' + $roleText + '“ wurde erfolgreich aktiviert, ist aber noch nicht im neuen Token enthalten.'
            ''
            "Tenant: $TenantFqdn"
            "Konto:  $Account"
            "Aktivierungszeit: $startText–$endText"
            ''
            "Versuch $Attempt von $MaximumAttempts."
            ''
            '[W] 10 Sekunden warten und Token erneut anfordern'
            '[R] Token jetzt erneut anfordern'
            '[A] Vorgang abbrechen'
            ''
        )

        foreach ($line in $lines) {
            $safeLine = Protect-SensitiveText -Value $line
            Write-Log -Message $safeLine -ConsoleLine @(New-ConsoleSegment -Text $safeLine)
        }

        $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

        while ($true) {
            Write-Log -Symbol Wait -Message 'Auswahl eingeben:'
            $choice = ([string] $ui.ReadLine()).Trim().ToUpperInvariant()

            switch ($choice) {
                'W' { return 'Wait' }
                'R' { return 'Retry' }
                'A' { return 'Abort' }
            }

            Write-Log -Level WARN -Message 'Bitte [W], [R] oder [A] eingeben.'
        }
}

function Get-ConsoleBox {
    <#
    .SYNOPSIS
    Baut einen mehrzeiligen Konsolenrahmen für Request-Snapshots und Beendigungsrückfragen auf.

    .DESCRIPTION
    Diese reine Formatierungsfunktion fasst zusammengehörige Schlüssel-Wert-Zeilen (Label und Text) in einem optischen
    Kasten für die Konsole zusammen, etwa vor der Annahme eines Governance Requests oder vor der Bestätigung zum
    Beenden einer Beziehung im Member-Tenant. Sie arbeitet ausschließlich im Arbeitsspeicher ohne Microsoft-Graph-Aufruf
    und verändert keine Fachdaten.

    .PARAMETER Title
    Überschrift in der oberen Rahmenlinie.

    .PARAMETER Row
    Objekte mit den Eigenschaften Label, Text und optional Color für jede Innenzeile.

    .PARAMETER Style
    Das Stilobjekt aus Get-ConsoleStyle.

    .PARAMETER Padding
    Anzahl führender Leerzeichen vor dem gesamten Rahmen.

    .OUTPUTS
    PSCustomObject mit der Eigenschaft Segment (Array von Konsolensegmenten).

    .NOTES
    Die Logdatei erhält anstelle des Rahmens stets reine Klartextzeilen über den Aufrufer.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [object[]] $Row,

        [Parameter(Mandatory)]
        [object] $Style,

        [int] $Padding = 0
    )

    # Spaltenbreite der Beschriftungen ermitteln und Kopf-, Inhalts- sowie Fußzeile des Rahmens zusammensetzen.
    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $space = ' ' * $Padding
    $labelWidth = [int] (@($Row | ForEach-Object { ([string] $_.Label).Length }) | Measure-Object -Maximum).Maximum
    $newLine = [Environment]::NewLine
    $segments = [System.Collections.Generic.List[object]]::new()

    $top = $space + $glyphs.BoxTop + $glyphs.BoxLine + ' ' + $Title + ' '
    $segments.Add((New-ConsoleSegment -Text ($top + ($glyphs.BoxLine * [Math]::Max(3, $script:ConsoleWidth - $top.Length))) -Color 'DarkGray'))

    foreach ($entry in $Row) {
        $segments.Add((New-ConsoleSegment -Text $newLine))
        $segments.Add((New-ConsoleSegment -Text ($space + $glyphs.BoxSide + ' ') -Color 'DarkGray'))
        $segments.Add((New-ConsoleSegment -Text (([string] $entry.Label).PadRight($labelWidth) + ' ') -Color 'DarkGray'))
        $segments.Add((New-ConsoleSegment -Text ([string] $entry.Text) -Color ([string] $entry.Color)))
    }

    $segments.Add((New-ConsoleSegment -Text $newLine))
    $segments.Add((New-ConsoleSegment -Text ($space + $glyphs.BoxBottom + ($glyphs.BoxLine * [Math]::Max(3, $script:ConsoleWidth - $Padding - 1))) -Color 'DarkGray'))

    return [pscustomobject]@{ Segment = $segments.ToArray() }
}

function Get-SummaryTable {
    <#
    .SYNOPSIS
    Erzeugt die formatierten Tabellenzeilen der Laufzusammenfassung aus den Member-Ergebnisobjekten.

    .DESCRIPTION
    Diese reine Berechnungsfunktion bereitet am Ende eines Laufs (Invoke-HandshakeBatch) die Ergebnisobjekte aller
    verarbeiteten Member-Tenants als farbige Konsolentabelle und als Klartextzeilen für die Logdatei auf. Sie arbeitet
    ausschließlich lesend im Speicher, ruft Microsoft Graph nicht auf und lässt die übergebenen Ergebnisobjekte völlig
    unverändert.

    .PARAMETER Result
    Die Ergebnisobjekte aus New-MemberResult. Darf leer sein.

    .PARAMETER Style
    Das Stilobjekt aus Get-ConsoleStyle.

    .OUTPUTS
    System.Object[]. Je Tabellenzeile ein PSCustomObject mit Plain und Segment.

    .NOTES
    Hebt positive Zähler für Änderungen grün und offene Warn-/Übersprungwerte gelb hervor.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Result,

        [Parameter(Mandatory)]
        [object] $Style
    )

    # Spaltenbreiten und Farbzuordnungen für Status- und Zählspalten festlegen.
    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $memberWidth = [Math]::Max(6, [int] (@($Result | ForEach-Object { ([string] $_.Member).Length }) | Measure-Object -Maximum).Maximum)
    $columns = @(
        [pscustomobject]@{ Name = 'Member'; Header = 'Member'; Width = $memberWidth; Right = $false }
        [pscustomobject]@{ Name = 'Status'; Header = 'Status'; Width = 7; Right = $false }
        [pscustomobject]@{ Name = 'Created'; Header = 'Created'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Renewed'; Header = 'Renewed'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Current'; Header = 'Current'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Orphans'; Header = 'Orphans'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Terminated'; Header = 'Terminated'; Width = 10; Right = $true }
        [pscustomobject]@{ Name = 'TerminationSkipped'; Header = 'TerminationSkipped'; Width = 18; Right = $true }
        [pscustomobject]@{ Name = 'TerminationDeclined'; Header = 'Abgelehnt'; Width = 9; Right = $true }
        [pscustomobject]@{ Name = 'Duration'; Header = 'Dauer'; Width = 8; Right = $false }
    )
    $statusColors = @{ Ready = 'Green'; Invited = 'Green'; Planned = 'Yellow'; Failed = 'Red' }
    $positiveColors = @{
        Created = 'Green'; Renewed = 'Green'; Terminated = 'Green'
        Orphans = 'Yellow'; TerminationSkipped = 'Yellow'; TerminationDeclined = 'Yellow'
    }
    $lines = [System.Collections.Generic.List[object]]::new()

    $addLine = {
        param([string[]] $Cell, [string[]] $CellColor, [string[]] $PlainCell)

        $segments = [System.Collections.Generic.List[object]]::new()
        $segments.Add((New-ConsoleSegment -Text '  '))

        for ($index = 0; $index -lt $columns.Count; $index++) {
            if ($index -gt 0) {
                $segments.Add((New-ConsoleSegment -Text ' '))
            }

            $text = if ($columns[$index].Right) { $Cell[$index].PadLeft($columns[$index].Width) } else { $Cell[$index].PadRight($columns[$index].Width) }
            $segments.Add((New-ConsoleSegment -Text $text -Color $CellColor[$index]))
        }

        $plain = (@(for ($index = 0; $index -lt $columns.Count; $index++) {
                    if ($columns[$index].Right) { $PlainCell[$index].PadLeft($columns[$index].Width) } else { $PlainCell[$index].PadRight($columns[$index].Width) }
                }) -join ' ').TrimEnd()
        $lines.Add([pscustomobject]@{ Plain = $plain; Segment = $segments.ToArray() })
    }

    # Kopfzeile, Trennlinie und Datenzeilen je Member erzeugen.
    $headerCells = @($columns | ForEach-Object { $_.Header })
    & $addLine $headerCells @($columns | ForEach-Object { 'Cyan' }) $headerCells
    & $addLine @($columns | ForEach-Object { [string] ($glyphs.Rule * $_.Width) }) @($columns | ForEach-Object { 'DarkGray' }) @($columns | ForEach-Object { [string] ('-' * $_.Width) })

    foreach ($entry in $Result) {
        $cells = [System.Collections.Generic.List[string]]::new()
        $colors = [System.Collections.Generic.List[string]]::new()

        foreach ($column in $columns) {
            $value = [string] (Get-SafeProperty -InputObject $entry -Name $column.Name -Default '')
            $color = ''

            if ($column.Name -eq 'Status') {
                $color = [string] $statusColors[$value]
            }
            elseif ($column.Name -eq 'Duration') {
                $color = 'DarkGray'
            }
            elseif ($column.Right) {
                $color = if ($value -eq '0' -or $value -eq '') { 'DarkGray' } elseif ($positiveColors.ContainsKey($column.Name)) { $positiveColors[$column.Name] } else { '' }
            }

            $cells.Add($value)
            $colors.Add($color)
        }

        & $addLine $cells.ToArray() $colors.ToArray() $cells.ToArray()
    }

    return $lines.ToArray()
}

function Write-RunSummary {
    <#
    .SYNOPSIS
    Gibt die Ergebnistabelle, abgelehnte Beendigungen und die Gesamtzahl der Anmeldungen eines Laufs aus.

    .DESCRIPTION
    Diese Darstellungsfunktion schließt End-to-End-Läufe in Invoke-HandshakeBatch ab. Sie gibt die Ergebnistabelle für
    alle bearbeiteten Member-Tenants, vom Operator verneinte Beendigungen sowie die Anzahl der Master001- und
    Member-Anmeldungen aus. Sie führt keinen Microsoft-Graph-Aufruf aus und verändert die Ergebnisobjekte nicht.

    .PARAMETER Result
    Die Member-Ergebnisobjekte des abgeschlossenen Laufs. Darf leer sein.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Bei leerer Ergebnisliste kehrt die Funktion ohne Ausgabe zurück.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Result
    )

    if (@($Result).Count -eq 0) {
        return
    }

    # Ergebnistabelle zeilenweise über Write-Log ausgeben.
    $style = Get-ConsoleStyle

    foreach ($tableLine in @(Get-SummaryTable -Result $Result -Style $style)) {
        Write-Log -Message $tableLine.Plain -ConsoleLine $tableLine.Segment
    }

    # Vom Operator abgelehnte Beendigungskandidaten explizit als nicht beendet aufführen.
    foreach ($memberName in @($script:DeclinedTerminations.Keys | Sort-Object)) {
        foreach ($declinedLabel in @($script:DeclinedTerminations[$memberName])) {
            Write-Log -Message "${memberName}: nicht beendet (Antwort Nein): $declinedLabel" -Symbol Info
        }
    }

    # Gesamtzahl der Browser-Anmeldungen getrennt nach Master001 und Member dokumentieren.
    $master = [int] $script:SignInTotals.Master
    $member = [int] $script:SignInTotals.Member
    Write-Log -Message "Anmeldungen: $($master + $member) (Master $master, Member $member)" -Symbol Info
}

# ---------------------------------------------------------------------------
# Fachliche Konsolenberichte für Rollen, Templates, Abgleich und Snapshots
# ---------------------------------------------------------------------------

function Write-GovernanceRoleReadyStatus {
    <#
    .SYNOPSIS
    Zeigt den erfolgreichen PIM-Rollenstatus getrennt vom Ablauf des aktuellen Zugriffstokens an.

    .DESCRIPTION
    Diese reine Darstellungsfunktion wird nach Initialize-GovernanceRole in Master001 oder einem Member-Tenant
    aufgerufen. Sie liest ausschließlich die bereits bestätigte Rolle, deren Zuweisungszeitraum und das Tokenablaufdatum
    aus der übergebenen Sitzung. Sie ruft weder AzureApiEngine noch Microsoft Graph auf, verändert keine Sitzungsdaten und
    gibt kein Geschäftsobjekt zurück. Das PIM-Aktivierungsfenster wird bewusst getrennt von der kürzeren oder längeren
    Laufzeit des aktuell ausgestellten Tokens dargestellt, damit die Tokenlebensdauer nicht als Rollenende missverstanden
    werden kann.

    .PARAMETER RoleEntry
    Aufgelöster Rolleneintrag mit RoleName der erfolgreich bereitgestellten Governance- oder Administrationsrolle.

    .PARAMETER State
    Bereits bestehender Zustand der Rolle: neu aktiviert, erneuert oder bereits aktiv.

    .PARAMETER Session
    Authentifizierte Governance-Sitzung mit RoleStartUtc, RoleEndUtc und dem Claims-Ablaufzeitpunkt des aktuellen Tokens.

    .OUTPUTS
    Kein Rückgabewert. Schreibt eine Statuszeile, das Rollenfenster und die aktuelle Tokenrestlaufzeit über Write-Log.

    .NOTES
    Fehlende Zeitwerte werden als nicht verfügbar bezeichnet und niemals aus dem jeweils anderen Zeitwert erfunden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [ValidateSet('neu aktiviert', 'erneuert', 'bereits aktiv')]
        [string] $State,

        [Parameter(Mandatory)]
        [object] $Session
    )

    # Statuswortlaut erhalten, damit eine neue Aktivierung, Erneuerung oder bereits vorhandene Rolle eindeutig bleibt.
    $roleName = [string] (Get-SafeProperty -InputObject $RoleEntry -Name 'RoleName')
    $headline = switch ($State) {
        'neu aktiviert' { "Rolle '$roleName' aktiviert." }
        'erneuert' { "Rolle '$roleName' erneuert." }
        default { "Rolle '$roleName' ist bereits aktiv." }
    }
    Write-Log -Symbol Done -Message $headline

    # Das tatsächliche PIM-Fenster unabhängig vom kürzer oder länger gültigen Zugriffstoken in Ortszeit ausgeben.
    $roleStart = Get-SafeProperty -InputObject $Session -Name 'RoleStartUtc'
    $roleEnd = Get-SafeProperty -InputObject $Session -Name 'RoleEndUtc'

    if ($null -ne $roleStart -and $null -ne $roleEnd) {
        $startLocal = ([DateTime] $roleStart).ToLocalTime()
        $endLocal = ([DateTime] $roleEnd).ToLocalTime()
        $rolePeriod = '{0:HH:mm}–{1:HH:mm} Uhr' -f $startLocal, $endLocal
        Write-Log -Indent 1 -Message "Rollenaktivierung: $rolePeriod"
    }
    elseif ($null -ne $roleEnd) {
        $endLocal = ([DateTime] $roleEnd).ToLocalTime()
        Write-Log -Indent 1 -Message "Rollenaktivierung gültig bis: $($endLocal.ToString('HH:mm')) Uhr"
    }
    else {
        Write-Log -Indent 1 -Message 'Rollenzuweisung: Dauerhaft aktiv.'
    }

    # Die Tokenlaufzeit direkt aus exp berechnen; ein begrenzender Rollenendpunkt darf diesen Wert nicht verkürzen.
    $claims = Get-SafeProperty -InputObject $Session -Name 'Claims'
    $tokenExpiry = if ($null -ne $claims) {
        Get-SafeProperty -InputObject $claims -Name 'Expires'
    }
    else {
        $null
    }

    if ($null -ne $tokenExpiry) {
        $tokenRemaining = [Math]::Max(
            0,
            [int] [Math]::Floor((([DateTime] $tokenExpiry).ToUniversalTime() - [DateTime]::UtcNow).TotalMinutes)
        )
        Write-Log -Indent 1 -Message "Aktuelles Token gültig für weitere $tokenRemaining Minuten."
    }
    else {
        Write-Log -Indent 1 -Message 'Aktuelles Token: Ablaufzeit nicht verfügbar.'
    }
}

function Get-RemainingTimeText {
    <#
    .SYNOPSIS
    Formatiert die verbleibende Sitzungs- und Rollenlaufzeit samt begrenzendem Faktor für Statusmeldungen.

    .DESCRIPTION
    Diese Hilfsfunktion erzeugt aus dem Ergebnis von Assert-SessionLifetime den Anzeigetext für delegierte
    Member-Rollenmeldungen (Restlaufzeit N min, begrenzt durch Rolle oder Token). Sie arbeitet rein im Speicher ohne
    Microsoft-Graph-Aufruf und verändert keine Daten.

    .PARAMETER Lifetime
    Das Laufzeitobjekt aus Assert-SessionLifetime mit RemainingMinutes und LimitedBy.

    .OUTPUTS
    System.String. Der formatierte Restlaufzeittext.

    .NOTES
    Wird für Rollen über Delegation ohne eigenes PIM-Enddatum in Pim.ps1 genutzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Lifetime
    )

    return "Restlaufzeit $($Lifetime.RemainingMinutes) min (begrenzt durch: $($Lifetime.LimitedBy))"
}

function Write-TokenRoleLog {
    <#
    .SYNOPSIS
    Protokolliert die im Token enthaltenen Rollen-IDs (Claim wids) zusammen mit den aus Master001 bekannten Rollen-IDs.

    .DESCRIPTION
    Diese Diagnose- und Darstellungsfunktion dokumentiert bei Delegations- und PIM-Prüfungen im Member-Tenant oder
    Master001, welche Verzeichnisrollen-IDs im aktuellen Zugriffstoken stehen und welche IDs aus Master001-Abfragen
    bekannt sind. Sie liest nur bereits im Speicher gehaltene Token-Claims, gibt niemals den Tokenwert aus, verändert
    keinen Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER Session
    Die zu protokollierende Governance-Sitzung (Master oder Member).

    .PARAMETER RoleOrder
    Die Rollennamen, deren bekannte IDs in der Meldung aufgeführt werden sollen.

    .PARAMETER Detail
    Schreibt die Meldung als Detailzeile (in der Logdatei immer sichtbar, auf der Konsole nur mit -Diagnostic).

    .OUTPUTS
    Kein Rückgabewert. Schreibt über Write-Log.

    .NOTES
    Rollen-IDs (Template-GUIDs von Verzeichnisrollen) sind keine Geheimnisse und erleichtern die GDAP-Fehleranalyse.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [string[]] $RoleOrder = $script:GovernanceRoleNames,

        [switch] $Detail
    )

    # Vorhandene wids-Einträge und bekannte Rollen-IDs aus der Master001-Sitzung lesbar gegenüberstellen.
    $wids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')
    $widsText = if ($wids.Count -gt 0) { $wids -join ', ' } else { 'keine' }
    $known = @(
        foreach ($governanceRoleName in $RoleOrder) {
            $knownId = [string] $script:GovernanceRoleIds[$governanceRoleName]
            $shownId = if ($knownId) { $knownId } else { 'nicht aus der Master-Sitzung ermittelt' }
            "$governanceRoleName = $shownId"
        }
    )

    Write-Log -Detail:$Detail -Message (
        "Rollen-IDs im Token (Claim wids) von '$($Session.Account)' in '$($Session.TenantFqdn)': $widsText. " +
        "Gesuchte Rollen laut Master-Sitzung: $($known -join '; ')."
    )
}

function Write-RoleFallbackWarning {
    <#
    .SYNOPSIS
    Gibt eine Rückfall-Warnung für Global Administrator höchstens einmal je Rolle und Tenant-Sitzung aus.

    .DESCRIPTION
    Diese Darstellungsfunktion warnt den Operator, wenn in Master001 oder einem Member-Tenant mangels primärer
    Governance-Rolle ersatzweise auf Global Administrator zurückgegriffen wird. Um doppelte Warnungen (etwa bei
    regulärer Member-Rolle und anschließender Beendigungsrolle) zu vermeiden, vermerkt sie bereits gemeldete Rollen in
    FallbackWarnedRoles auf dem Sitzungsobjekt. Sie ruft Microsoft Graph nicht auf und verändert keinen Tenant-Zustand.

    .PARAMETER Session
    Das Sitzungsobjekt (PSObject oder IDictionary) des betreffenden Tenants.

    .PARAMETER RoleDisplayName
    Der Anzeigename der verwendeten Rückfall-Rolle.

    .PARAMETER Message
    Der auszugebende Warnungstext.

    .OUTPUTS
    Kein Rückgabewert. Gibt beim ersten Auftreten je Sitzung eine WARN-Zeile über Write-Log aus.

    .NOTES
    Greift direkt auf die Eigenschaft FallbackWarnedRoles zu, damit HashSet[string] nicht durch die Pipeline entpackt wird.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $RoleDisplayName,

        [Parameter(Mandatory)]
        [string] $Message
    )

    # Vorhandene HashSet-Menge direkt ohne Pipeline-Unrolling aus dem Sitzungsobjekt entnehmen.
    $stored = $null
    $isDictionary = ($Session -is [System.Collections.IDictionary])

    if ($isDictionary) {
        if ($Session.Contains('FallbackWarnedRoles')) {
            $stored = $Session['FallbackWarnedRoles']
        }
    }
    elseif ($null -ne $Session.PSObject.Properties['FallbackWarnedRoles']) {
        $stored = $Session.PSObject.Properties['FallbackWarnedRoles'].Value
    }

    if ($stored -is [System.Collections.Generic.HashSet[string]]) {
        $warnedSet = $stored
    }
    else {
        $warnedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($warnedRole in @($stored)) {
            if (-not [string]::IsNullOrWhiteSpace([string] $warnedRole)) {
                [void] $warnedSet.Add([string] $warnedRole)
            }
        }

        if ($isDictionary) {
            $Session['FallbackWarnedRoles'] = $warnedSet
        }
        else {
            Set-PlanValue -Plan $Session -Name 'FallbackWarnedRoles' -Value $warnedSet
        }
    }

    # Nur beim ersten Vermerk dieser Rolle in der Sitzung warnen.
    if (-not $warnedSet.Add($RoleDisplayName)) {
        return
    }

    Write-Log -Level WARN -Message $Message
}

function Write-TerminationFallbackWarning {
    <#
    .SYNOPSIS
    Gibt die einmalige Rückfall-Warnung aus, wenn zum Beenden einer Beziehung Global Administrator über PIM genutzt wird.

    .DESCRIPTION
    Diese Darstellungsfunktion formuliert für den Member-Tenant die Warnung, dass Tenant Governance Relationship
    Administrator weder aktiv noch berechtigt ist und daher Global Administrator herangezogen wird. Sie delegiert die
    Einmaligkeitsprüfung an Write-RoleFallbackWarning, führt keinen Microsoft-Graph-Aufruf aus und verändert keinen
    Tenant-Zustand.

    .PARAMETER Session
    Die aktive Member-Sitzung.

    .PARAMETER Plan
    Der aufgelöste Rollenplan aus Resolve-TerminationRolePlan.

    .OUTPUTS
    Kein Rückgabewert. Schreibt höchstens einmal je Sitzung eine WARN-Zeile über Write-Log.

    .NOTES
    Wird von Resolve-TerminationPrerequisite und Complete-TerminationRole genutzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Plan
    )

    Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $Plan.RoleName) -Message (
        "Rückfall auf '$($Plan.RoleName)' zum Beenden in '$($Session.TenantFqdn)': '$($script:TerminationRoleName)' ist " +
        'weder aktiv noch in PIM berechtigt; die Rolle ist weitreichender als zum Beenden einer Beziehung nötig.'
    )
}

function Write-ReconciliationReport {
    <#
    .SYNOPSIS
    Gibt das vollständige Abgleichergebnis zwischen Master001-Templates und Member-Beziehungen auf der Konsole aus.

    .DESCRIPTION
    Diese Darstellungsfunktion berichtet sowohl in Compare-GovernanceRelationship.ps1 als auch in Invoke-MemberPhase2
    und New-GovernanceRelationshipRequest.ps1 die Klassifikation jedes Templates und jeder Beziehung (Missing, Stale,
    Current, PendingRequest, EmptyTemplate, Orphan, Empty und OtherGroup). Orphan und Empty erscheinen als Warnung ohne
    Rückfrage. Die Funktion arbeitet rein lesend auf dem übergebenen Abgleichobjekt, ruft Microsoft Graph nicht auf und
    verändert weder das Abgleichobjekt noch den Tenant-Zustand.

    .PARAMETER Member
    Der FQDN des ausgewerteten Member-Tenants für die Meldungszeilen.

    .PARAMETER Reconciliation
    Das Ergebnisobjekt aus Get-ReconciliationPlan.

    .PARAMETER TemplatesLoaded
    Gibt an, ob Master001 eine gültige Template-Liste geliefert hat, sodass Kandidaten grundsätzlich beendbar wären.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die Zusammenfassung und Einzelbefunde über Write-Log.

    .NOTES
    Stellt während der Discovery- und Vergleichsphase niemals interaktive Bestätigungsfragen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Reconciliation,

        [bool] $TemplatesLoaded = $false
    )

    # Kopfzeile mit allen Klassifikationszählern für den Member ausgeben.
    $summary = (
        "Missing $(@($Reconciliation.Missing).Count), Stale $(@($Reconciliation.Stale).Count), " +
        "Current $(@($Reconciliation.Current).Count), PendingRequest $(@($Reconciliation.PendingRequest).Count), " +
        "Orphan $(@($Reconciliation.Orphan).Count), Empty $(@($Reconciliation.Empty).Count), " +
        "OtherGroup $(@($Reconciliation.OtherGroup).Count)"
    )
    Write-Log -Symbol Info -Message "Abgleich für ${Member}: $summary."

    # Einzelzeilen je Template-Status (Missing, Stale, Current, PendingRequest, EmptyTemplate) protokollieren.
    foreach ($entry in @($Reconciliation.Missing)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.DisplayName)' (Version $(Get-VersionText -Value $entry.Version)): keine aktive " +
            'Beziehung (Missing); ein Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Stale)) {
        $actual = (Get-RelationshipPolicy -Relationship $entry.Relationship).Version
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung hat die Version " +
            "$(Get-VersionText -Value $actual), das Template die Version $(Get-VersionText -Value $entry.Template.Version) " +
            '(Stale); ein neuer Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Current)) {
        Write-Log -Symbol Done -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung ist aktuell (Current, Version " +
            "$(Get-VersionText -Value $entry.Template.Version))."
        )
    }

    foreach ($entry in @($Reconciliation.PendingRequest)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Ein offener Request besteht bereits (PendingRequest, " +
            "ID $($entry.Request.Id)); es wird kein weiterer angelegt."
        )
    }

    foreach ($entry in @($Reconciliation.EmptyTemplate)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.DisplayName)' hat weder Rollenzuweisungen noch Anwendungen und keine " +
            'Beziehung; es wird kein Request angelegt.'
        )
    }

    # Verwaiste und leere Beziehungen als WARN kennzeichnen; Beziehungen anderer Gruppen neutral dokumentieren.
    foreach ($entry in @($Reconciliation.Orphan)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        $note = if ($TemplatesLoaded -and (Test-TerminationEligible -Relationship $entry)) {
            'Sie kommt in der Phase BEENDEN zum Beenden in Frage.'
        }
        else {
            'Sie wird nicht beendet.'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${Member}: Verwaiste Beziehung $relationshipId (Orphan): Zu ihrer Template-ID '$($policy.PolicyId)' " +
            "gibt es im Master kein Template. $note"
        )
    }

    foreach ($entry in @($Reconciliation.Empty)) {
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry.Relationship -Name 'id')
        $note = if ($TemplatesLoaded -and (Test-TerminationEligible -Relationship $entry.Relationship)) {
            'Sie kommt in der Phase BEENDEN zum Beenden in Frage.'
        }
        else {
            'Sie wird nicht beendet.'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${Member}: Leere Beziehung $relationshipId (Empty): Das Template '$($entry.Template.DisplayName)' hat " +
            "weder Rollenzuweisungen noch Anwendungen. $note Sie wird nicht erneuert."
        )
    }

    foreach ($entry in @($Reconciliation.OtherGroup)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Die Beziehung $relationshipId gehört zum Template '$($policy.PolicyId)', das nicht zu den " +
            'verwalteten Templates dieser Tenant-Gruppe zählt (OtherGroup); sie wird ignoriert.'
        )
    }
}

function Write-GovernanceComparisonSummary {
    <#
    .SYNOPSIS
    Gibt nach einem Governance-Vergleich die aggregierte und pro Member zusammengefasste Lage auf Deutsch aus.

    .DESCRIPTION
    Diese reine Konsolenfunktion verwendet Get-GovernanceComparisonOverview auf den strukturierten Ergebnissen von
    Invoke-GovernanceRelationshipComparison. Sie trennt Memberzählungen von Current-, Missing-, Stale-,
    PendingRequest-, Orphan-, Empty- und OtherGroup-Treffern, zeigt fehlgeschlagene Member und leitet ausschließlich
    informative nächste Schritte ab: die historischen Direktaktionen -Action 6 (Requests anlegen) und -Action 7
    (Requests annehmen) sowie für Orphan und Empty die sichtbare Option [6]. Sie ruft Microsoft Graph nicht auf, verändert
    keine Objekte und startet keinen weiteren Menüvorgang automatisch.

    .PARAMETER Result
    Strukturierte Vergleichsergebnisse aus Compare-GovernanceRelationship.ps1.

    .OUTPUTS
    Kein Rückgabewert. Schreibt Gesamt-, Fehler- und Memberübersicht sowie unverbindliche nächste Schritte über Write-Log.

    .NOTES
    OtherGroup wird gezählt, aber nicht als eigener Handlungsbedarf empfohlen.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceComparisonOverview -Result $Result
    Write-Log -Message ''
    Write-Log -Message 'GESAMTÜBERSICHT'
    Write-Log -Message '---------------'
    Write-Log -Message "Verarbeitete Member:         $($overview.ProcessedMembers)"
    Write-Log -Message "Erfolgreich geprüft:          $($overview.SuccessfulMembers)"
    Write-Log -Message "Fehlgeschlagene Member:        $($overview.FailedMembers)"
    Write-Log -Message "Member mit Handlungsbedarf:   $($overview.ActionableMembers)"
    Write-Log -Message "Member ohne Handlungsbedarf:  $($overview.NoActionMembers)"
    Write-Log -Message ''
    Write-Log -Message "Current:                     $($overview.Current)"
    Write-Log -Message "Missing:                     $($overview.Missing)"
    Write-Log -Message "Stale:                       $($overview.Stale)"
    Write-Log -Message "PendingRequest:              $($overview.PendingRequest)"
    Write-Log -Message "Orphan:                      $($overview.Orphan)"
    Write-Log -Message "Empty:                       $($overview.Empty)"
    Write-Log -Message "OtherGroup:                  $($overview.OtherGroup)"

    # Fehlgeschlagene Member getrennt aufführen; die vollständige Ausnahme bleibt im vorhandenen Diagnosepfad.
    if (@($overview.FailedMember).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'FEHLGESCHLAGENE MEMBER'
        Write-Log -Message '----------------------'

        foreach ($failure in @($overview.FailedMember)) {
            Write-Log -Message "$($failure.Member) | $(Protect-SensitiveText -Value $failure.Message)"
        }
    }

    Write-Log -Message ''
    Write-Log -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        $memberText = [string] $row.Member

        if ([string]::IsNullOrWhiteSpace($memberText)) {
            $memberText = [string] $row.MemberTenantId
        }

        Write-Log -Message (
            "$memberText | Current $($row.Current) | Missing $($row.Missing) | Stale $($row.Stale) | " +
            "Pending $($row.PendingRequest) | Orphan $($row.Orphan) | Empty $($row.Empty) | Fehler $($row.ErrorCount)"
        )
    }

    # Empfehlungen ausschließlich aus den strukturierten Klassifikationen ableiten, ohne eine weitere Operation zu starten.
    Write-Log -Message ''
    Write-Log -Message 'NÄCHSTE SCHRITTE'
    Write-Log -Message '----------------'
    $requestWork = [int] $overview.Missing + [int] $overview.Stale
    $candidateWork = [int] $overview.Orphan + [int] $overview.Empty

    if ($requestWork -gt 0) {
        Write-Log -Message "$($overview.Missing) fehlende und $($overview.Stale) veraltete Beziehungen wurden gefunden."
        Write-Log -Message "Historische Direktaktion -Action 6 verwenden, um $requestWork Governance-Requests anzulegen."
    }

    if ([int] $overview.PendingRequest -gt 0) {
        Write-Log -Message "$($overview.PendingRequest) ausstehende Governance-Requests wurden gefunden."
        Write-Log -Message 'Historische Direktaktion -Action 7 verwenden, um diese Requests anzunehmen und zu überprüfen.'
    }

    if ($candidateWork -gt 0) {
        Write-Log -Message "$candidateWork verwaiste oder leere Beziehungen wurden gefunden."
        Write-Log -Message 'Option [6] Remove-GovernanceRelationshipCandidate verwenden, um die Beendigungskandidaten zu prüfen.'
    }

    if ($requestWork -eq 0 -and [int] $overview.PendingRequest -eq 0 -and $candidateWork -eq 0 -and [int] $overview.FailedMembers -eq 0) {
        Write-Log -Message 'Es ist keine Aktion erforderlich.'
    }

    if ([int] $overview.FailedMembers -gt 0) {
        Write-Log -Message (
            'Die fehlgeschlagenen Member müssen geprüft werden, bevor der Gesamtzustand als vollständig beurteilt werden kann.'
        )
    }
}

function Format-GovernanceMemberIdentity {
    <#
    .SYNOPSIS
    Formatiert eine konfigurierte Member-Identität ohne doppelten FQDN und mit sicherer Tenant-ID-Fallbacklogik.

    .DESCRIPTION
    Diese reine Präsentationshilfe trennt den konfigurierten Anzeigenamen vom kanonischen FQDN. Ein vorhandener Name, der
    sich vom FQDN unterscheidet, wird als "Name | FQDN" ausgegeben; fehlt der Name oder entspricht er dem FQDN, erscheint
    der FQDN genau einmal. Nur wenn weder Name noch FQDN vorliegt, wird die bereits aufgelöste Tenant-ID angezeigt. Die
    Funktion ruft keine Konfiguration, kein Verzeichnis und keinen Microsoft-Graph-Endpunkt auf.

    .PARAMETER Identity
    Ergebnis-, Assessment-, Auswahl- oder Fehlerobjekt mit MemberName, MemberTenantFqdn und MemberTenantId.

    .OUTPUTS
    System.String. Sichere kompakte Darstellung einer einzelnen Member-Identität.

    .NOTES
    Der FQDN wird niemals als künstlicher Anzeigename interpretiert; diese Trennung verhindert "FQDN | FQDN".
    #>
    param(
        [AllowNull()]
        [object] $Identity
    )

    $memberName = ([string] (Get-SafeProperty -InputObject $Identity -Name 'MemberName')).Trim()
    $memberFqdn = ([string] (Get-SafeProperty -InputObject $Identity -Name 'MemberTenantFqdn')).Trim()

    if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $Identity -Name 'MemberFqdn')).Trim()
    }

    if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $Identity -Name 'Member')).Trim()
    }

    $memberTenantId = ([string] (Get-SafeProperty -InputObject $Identity -Name 'MemberTenantId')).Trim()

    if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
        $memberTenantId = ([string] (Get-SafeProperty -InputObject $Identity -Name 'TenantId')).Trim()
    }

    if (
        -not [string]::IsNullOrWhiteSpace($memberName) -and
        -not [string]::IsNullOrWhiteSpace($memberFqdn) -and
        -not [string]::Equals(
            $memberName,
            $memberFqdn,
            [System.StringComparison]::OrdinalIgnoreCase
        )
    ) {
        return "$memberName | $memberFqdn"
    }

    if (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
        return $memberFqdn
    }

    if (-not [string]::IsNullOrWhiteSpace($memberName)) {
        return $memberName
    }

    if (-not [string]::IsNullOrWhiteSpace($memberTenantId)) {
        return $memberTenantId
    }

    return 'Unbekannter Member'
}

function Write-GovernanceMaintenanceAssessmentSummary {
    <#
    .SYNOPSIS
    Rendert den finalen read-only Vergleich mit expliziter Onboarding-Grenze und orthogonalen Requestzuständen.

    .DESCRIPTION
    Diese reine Präsentationsfunktion gehört ausschließlich zur sichtbaren Option [4]. Sie trennt Maintenance,
    InitialOnboardingRequired, PendingOnboarding und Failed auf Memberebene und zeigt aktuelle Beziehungen nur als
    Zusammenfassungszähler. Detailzeilen werden auf Handlungsbedarf, Duplikate und Datenverfügbarkeit beschränkt. Die
    Funktion ruft keinen Graph-Endpunkt auf, verändert keine Ergebnisobjekte und startet keine Folgeoperation.

    .PARAMETER Result
    Erweiterte Vergleichsergebnisse aus Invoke-GovernanceRelationshipComparison -AssessmentContract.

    .OUTPUTS
    Kein Rückgabewert. Schreibt Gesamt-, Member-, Handlungs-, Onboarding- und Fehlerabschnitte über Write-Log.

    .NOTES
    Empfehlungen nennen ausschließlich die finalen sichtbaren Optionen [1], [5] und [6].
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceMaintenanceOverview -Result $Result
    Write-Log -Message ''
    Write-Log -Message 'BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS'
    Write-Log -Message '-------------------------------------'
    Write-Log -Message "Verarbeitete Member:         $($overview.ProcessedMembers)"
    Write-Log -Message "Erfolgreich geprüft:         $($overview.SuccessfulMembers)"
    Write-Log -Message "Fehlgeschlagene Member:      $($overview.FailedMembers)"
    Write-Log -Message "Onboarding erforderlich:     $($overview.OnboardingRequiredMembers)"
    Write-Log -Message "Onboarding ausstehend:       $($overview.PendingOnboardingMembers)"
    Write-Log -Message "Member mit Handlungsbedarf:  $($overview.ActionableMembers)"
    Write-Log -Message "Member ohne Handlungsbedarf: $($overview.NoActionMembers)"
    Write-Log -Message ''
    Write-Log -Message "Current:                $($overview.Current)"
    Write-Log -Message "Missing:                $($overview.Missing)"
    Write-Log -Message "Stale:                  $($overview.Stale)"
    Write-Log -Message "PendingRequest:         $($overview.PendingRequest)"
    Write-Log -Message "Orphan:                 $($overview.Orphan)"
    Write-Log -Message "Empty:                  $($overview.Empty)"
    Write-Log -Message "OtherGroup:             $($overview.OtherGroup)"
    Write-Log -Message "Doppelte Beziehungen:   $($overview.DuplicateRelationships)"
    Write-Log -Message "Doppelte Requests:      $($overview.DuplicateRequests)"
    Write-Log -Message "Unklarer Requeststatus: $($overview.UnknownRequest)"
    Write-Log -Message "Daten nicht verfügbar:  $($overview.DataUnavailable)"

    $maintenanceRows = @(
        $overview.MemberRows |
            Where-Object { [string] $_.AssessmentState -eq 'Maintenance' }
    )

    if ($maintenanceRows.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'MEMBER-ÜBERSICHT'
        Write-Log -Message '----------------'

        for ($index = 0; $index -lt $maintenanceRows.Count; $index++) {
            $row = $maintenanceRows[$index]
            $memberIdentity = Format-GovernanceMemberIdentity -Identity $row
            Write-Log -Message "[$($index + 1)] $memberIdentity"
            Write-Log -Indent 1 -Message "Current:        $($row.Current)"
            Write-Log -Indent 1 -Message "Missing:        $($row.Missing)"
            Write-Log -Indent 1 -Message "Stale:          $($row.Stale)"
            Write-Log -Indent 1 -Message "PendingRequest: $($row.PendingRequest)"
            Write-Log -Indent 1 -Message "Orphan:         $($row.Orphan)"
            Write-Log -Indent 1 -Message "Empty:          $($row.Empty)"
            Write-Log -Indent 1 -Message "OtherGroup:     $($row.OtherGroup)"

            if ([int] $row.DuplicateRelationships -gt 0 -or [int] $row.DuplicateRequests -gt 0) {
                Write-Log -Indent 1 -Message (
                    "Duplikate: Beziehungen $($row.DuplicateRelationships), Requests $($row.DuplicateRequests)"
                )
            }

            if ([int] $row.DataUnavailable -gt 0) {
                Write-Log -Indent 1 -Message "Daten nicht verfügbar: $($row.DataUnavailable)"
            }

            if ([int] $row.UnknownRequest -gt 0) {
                Write-Log -Indent 1 -Message "Unklarer Requeststatus: $($row.UnknownRequest)"
            }
        }
    }

    $actionResults = @(
        $Result |
            Where-Object {
                [string] $_.AssessmentState -eq 'Maintenance'
            }
    )
    $actionItems = @(
        foreach ($memberResult in $actionResults) {
            foreach ($assessment in @(Get-SafeArray -InputObject $memberResult -Name 'Assessments')) {
                if (
                    [bool] (Get-SafeProperty -InputObject $assessment -Name 'ActionRequired' -Default $false) -or
                    [string] $assessment.RequestState -eq 'Unknown'
                ) {
                    [pscustomobject]@{
                        Member     = $memberResult
                        Assessment = $assessment
                    }
                }
            }
        }
    )

    if ($actionItems.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'HANDLUNGSBEDARF'
        Write-Log -Message '---------------'

        foreach ($entry in $actionItems) {
            $assessment = $entry.Assessment
            $member = $entry.Member
            $templateText = [string] $assessment.TemplateDisplayName

            if ([string]::IsNullOrWhiteSpace($templateText)) {
                $templateText = [string] $assessment.TemplateId
            }

            $memberIdentity = Format-GovernanceMemberIdentity -Identity $member
            Write-Log -Message "$memberIdentity | $templateText"
            Write-Log -Indent 1 -Message (
                "Beziehungszustand: $($assessment.RelationshipState); " +
                "Requestzustand: $($assessment.RequestState)"
            )
            Write-Log -Indent 1 -Message ([string] $assessment.ClassificationReason)

            $assessmentDiagnostics = @(
                Get-SafeArray -InputObject $assessment -Name 'Diagnostics'
            )

            if ($assessmentDiagnostics.Count -gt 0) {
                Write-Log -Indent 1 -Message "Diagnose: $($assessmentDiagnostics -join ' ')"
            }
        }
    }

    if (@($overview.OnboardingRequired).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'ONBOARDING ERFORDERLICH'
        Write-Log -Message '-----------------------'

        for ($index = 0; $index -lt @($overview.OnboardingRequired).Count; $index++) {
            $row = @($overview.OnboardingRequired)[$index]
            $memberIdentity = Format-GovernanceMemberIdentity -Identity $row
            Write-Log -Message "[$($index + 1)] $memberIdentity"
            Write-Log -Indent 1 -Message 'Nächster Schritt: Option [1] Invoke-GovernanceTenantOnboarding'
        }
    }

    if (@($overview.PendingOnboarding).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'AUSSTEHENDES ONBOARDING'
        Write-Log -Message '-----------------------'

        for ($index = 0; $index -lt @($overview.PendingOnboarding).Count; $index++) {
            $row = @($overview.PendingOnboarding)[$index]
            $memberIdentity = Format-GovernanceMemberIdentity -Identity $row
            Write-Log -Message "[$($index + 1)] $memberIdentity"
            Write-Log -Indent 1 -Message 'Nächster Schritt: Option [1] Invoke-GovernanceTenantOnboarding'
        }
    }

    if (@($overview.FailedMember).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'FEHLGESCHLAGENE MEMBER'
        Write-Log -Message '----------------------'

        for ($index = 0; $index -lt @($overview.FailedMember).Count; $index++) {
            $failure = @($overview.FailedMember)[$index]
            $memberIdentity = Format-GovernanceMemberIdentity -Identity $failure
            Write-Log -Message "[$($index + 1)] $memberIdentity"
            Write-Log -Indent 1 -Message "Fehler: $(Protect-SensitiveText -Value $failure.Message)"
        }
    }

    Write-Log -Message ''
    Write-Log -Message 'NÄCHSTE SCHRITTE'
    Write-Log -Message '----------------'

    if (@($overview.OnboardingRequired).Count + @($overview.PendingOnboarding).Count -gt 0) {
        Write-Log -Message 'Option [1] Invoke-GovernanceTenantOnboarding für die angezeigten Onboarding-Fälle verwenden.'
    }

    $updateWork = 0

    foreach ($maintenanceResult in $actionResults) {
        $maintenanceCounts = Get-SafeProperty -InputObject $maintenanceResult -Name 'Counts'

        if ($null -ne $maintenanceCounts) {
            $updateWork += (
                [int] (Get-SafeProperty -InputObject $maintenanceCounts -Name 'Missing' -Default 0) +
                [int] (Get-SafeProperty -InputObject $maintenanceCounts -Name 'Stale' -Default 0) +
                [int] (Get-SafeProperty -InputObject $maintenanceCounts -Name 'PendingRequest' -Default 0)
            )
        }
        else {
            $maintenanceAssessments = @(Get-SafeArray -InputObject $maintenanceResult -Name 'Assessments')
            $fallbackCounts = Get-GovernanceComparisonCounts -Assessment $maintenanceAssessments
            $updateWork += $fallbackCounts.Missing + $fallbackCounts.Stale + $fallbackCounts.PendingRequest
        }
    }

    if ($updateWork -gt 0) {
        Write-Log -Message 'Option [5] Update-GovernanceRelationship verwenden.'
    }

    $cleanupWork = [int] $overview.Orphan + [int] $overview.Empty

    if ($cleanupWork -gt 0) {
        Write-Log -Message 'Option [6] Remove-GovernanceRelationshipCandidate verwenden.'
    }

    if (
        @($overview.OnboardingRequired).Count -eq 0 -and
        @($overview.PendingOnboarding).Count -eq 0 -and
        [int] $overview.ActionableMembers -eq 0 -and
        [int] $overview.FailedMembers -eq 0
    ) {
        Write-Log -Message 'Es ist keine Aktion erforderlich.'
    }

    if ([int] $overview.FailedMembers -gt 0) {
        Write-Log -Message (
            'Die Gesamtbewertung ist unvollständig. Fehlgeschlagene Member müssen geprüft werden.'
        )
    }
}

function Read-GovernanceUpdatePlanDecision {
    <#
    .SYNOPSIS
    Bestätigt den vollständig angezeigten Update-Plan vor dem ersten POST mit F oder A.

    .DESCRIPTION
    Diese reine Konsolenentscheidung gehört ausschließlich zu sichtbarer Option [5]. Sie zeigt keine Rohobjekte und
    fragt nur nach Fortfahren oder Abbrechen. Eine leere oder ungültige Eingabe wird wiederholt. In nicht interaktiven
    Aufrufen fehlt die Entscheidung; Automatisierung muss -Confirm:$false beziehungsweise den vorhandenen
    Automatisierungsschalter ausdrücklich setzen. Die Funktion ruft weder Engine noch Microsoft Graph auf.

    .PARAMETER MemberPlan
    Bereits vollständig berechnete Member- und Item-Pläne.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. Continue oder Abort.

    .NOTES
    Die Planbestätigung ist von den späteren Request-Bestätigungen J/A/N/K/S/? getrennt.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        throw (
            'Der Aktualisierungsplan erfordert eine interaktive Bestätigung. Für nicht interaktive Ausführung ' +
            '-Confirm:$false verwenden.'
        )
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    Write-Log -Message ''
    Write-Log -Message 'PLAN BESTÄTIGEN'
    Write-Log -Message '--------------'

    foreach ($line in @(
            '[F] Fortfahren'
            '[A] Abbrechen'
        )) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $answer = ([string] $ui.ReadLine()).Trim().ToUpperInvariant()

        switch ($answer) {
            'F' { return 'Continue' }
            'A' { return 'Abort' }
        }

        Write-Log -Level WARN -Message 'Bitte [F] Fortfahren oder [A] Abbrechen auswählen.'
    }
}

function Write-GovernanceMaintenanceUpdatePlan {
    <#
    .SYNOPSIS
    Rendert den schreibfreien Aktualisierungsplan mit jedem Member, jedem Template-Item und abgestimmten Zählern.

    .DESCRIPTION
    Diese reine Konsolenfunktion der sichtbaren Option [5] wird vor der F/A-Entscheidung aufgerufen. Gesamt- und
    Memberzähler stammen ausschließlich aus Get-GovernanceMaintenanceUpdatePlanOverview und damit aus derselben
    Items-Sammlung, die die Ausführung verwendet. Jede Memberzeile zeigt die konfigurierte Identität. Jedes ausführbare,
    blockierte, ausgeschlossene, nur zu bereinigende oder nur zu onboardende Item wird mit Zustand, Version,
    statusbewusstem Requestzustand, Aktion, Request- und Beziehungsevidenz angezeigt; blockierte Items zusätzlich mit
    strukturiertem Grund, Diagnose und nächstem Schritt, ausgeschlossene OtherGroup-Items mit dem Hinweis, dass sie kein
    Fehler sind. Liegt Request-Historie vor, folgt der informative Abschnitt REQUEST-HISTORIE mit Zählern, höchstens
    fünf angenommenen Request-IDs und Hinweisen; Einzelrequests erscheinen nur mit -Diagnostic als Detailzeilen.
    Aktuelle Items erscheinen nur als Zähler. Ein negatives Konsistenzergebnis wird sichtbar ausgegeben. Die Funktion
    verändert weder Plan noch Tenant, ruft Microsoft Graph nicht auf und gibt keine Rohobjekte aus.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceMaintenanceUpdatePlan.

    .PARAMETER Consistency
    Optionales Ergebnis aus Test-GovernanceMaintenanceUpdatePlanConsistency.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Die Schleifenvariablen heißen bewusst nicht $memberPlan: PowerShell-Variablen sind nicht case-sensitiv, und die
    [object[]]-Typbindung des Parameters würde jedes Planobjekt in ein Array umwandeln.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @(),

        [AllowNull()]
        [object] $Consistency = $null
    )

    $planOverview = Get-GovernanceMaintenanceUpdatePlanOverview -MemberPlan $MemberPlan
    $versionArrow = if ((Get-ConsoleStyle).Unicode) { [string] [char] 0x2192 } else { '->' }
    $formatLine = {
        param(
            [string] $Label,

            [AllowNull()]
            [object] $Value,

            [int] $Width
        )

        $Label.PadRight([Math]::Max($Width, $Label.Length + 1)) + [string] $Value
    }

    Write-Log -Message ''
    Write-Log -Message 'AKTUALISIERUNGSPLAN'
    Write-Log -Message '-------------------'

    foreach ($summaryEntry in @(
            @{ Label = 'Ausgewählte Member:'; Value = $planOverview.SelectedMembers }
            @{ Label = 'Betroffene Member:'; Value = $planOverview.AffectedMembers }
            @{ Label = 'Updates erforderlich:'; Value = $planOverview.UpdatesRequired }
            @{ Label = 'Bereits ausstehend:'; Value = $planOverview.ExistingPending }
            @{ Label = 'Neu anzulegende Requests:'; Value = $planOverview.NewRequests }
            @{ Label = 'Blockierte Member:'; Value = $planOverview.BlockedMembers }
            @{ Label = 'Blockierte Elemente:'; Value = $planOverview.BlockedItems }
        )) {
        Write-Log -Message (& $formatLine $summaryEntry.Label $summaryEntry.Value 27)
    }

    if ([int] $planOverview.AcceptedUnverified -gt 0) {
        Write-Log -Message (
            & $formatLine 'Bereits angenommen, nur Verifikation:' $planOverview.AcceptedUnverified 27
        )
    }

    if ([int] $planOverview.ExcludedItems -gt 0) {
        Write-Log -Message (& $formatLine 'Ausgeschlossene Elemente:' $planOverview.ExcludedItems 27)
    }

    $planRows = @($planOverview.MemberRows)

    for ($rowIndex = 0; $rowIndex -lt $planRows.Count; $rowIndex++) {
        $planRow = $planRows[$rowIndex]
        $memberNumber = $rowIndex + 1
        Write-Log -Message ''
        Write-Log -Message "[$memberNumber] $(Format-GovernanceMemberIdentity -Identity $planRow)"
        Write-Log -Indent 2 -Message (& $formatLine 'Missing:' $planRow.Missing 12)
        Write-Log -Indent 2 -Message (& $formatLine 'Stale:' $planRow.Stale 12)
        Write-Log -Indent 2 -Message (& $formatLine 'Pending:' $planRow.ExistingPending 12)
        Write-Log -Indent 2 -Message (& $formatLine 'Blockiert:' $planRow.BlockedItems 12)

        foreach ($optionalCounter in @(
                @{ Label = 'Angenommen:'; Value = [int] $planRow.AcceptedUnverified }
                @{ Label = 'Aktuell:'; Value = [int] $planRow.Current }
                @{ Label = 'Ausgeschlossen:'; Value = [int] $planRow.ExcludedItems }
                @{ Label = 'Nur Bereinigung:'; Value = [int] $planRow.CleanupOnly }
                @{ Label = 'Nur Onboarding:'; Value = [int] $planRow.OnboardingOnly }
            )) {
            if ($optionalCounter.Value -gt 0) {
                Write-Log -Indent 2 -Message (& $formatLine $optionalCounter.Label $optionalCounter.Value 12)
            }
        }

        $rowItems = @($planRow.Items)
        $displayItems = @(
            $rowItems |
                Where-Object {
                    [string] (Get-SafeProperty -InputObject $_ -Name 'State') -in $script:MaintenanceActionableStates
                }
            $rowItems |
                Where-Object {
                    [string] (Get-SafeProperty -InputObject $_ -Name 'State') -in $script:MaintenanceBlockedStates
                }
            $rowItems |
                Where-Object {
                    $displayState = [string] (Get-SafeProperty -InputObject $_ -Name 'State')
                    $displayState -ne 'Current' -and
                    $displayState -notin $script:MaintenanceActionableStates -and
                    $displayState -notin $script:MaintenanceBlockedStates
                }
        )

        if ($displayItems.Count -eq 0) {
            Write-Log -Indent 2 -Message 'Keine fehlenden, veralteten oder blockierten Elemente.'
            continue
        }

        for ($itemIndex = 0; $itemIndex -lt $displayItems.Count; $itemIndex++) {
            $displayItem = $displayItems[$itemIndex]
            $presentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $displayItem
            $itemMarker = "[$memberNumber.$($itemIndex + 1)]"
            $detailPrefix = ' ' * ($itemMarker.Length + 1)
            $itemTemplateId = [string] (Get-SafeProperty -InputObject $displayItem -Name 'TemplateId')
            $baselineIds = @(Get-SafeArray -InputObject $displayItem -Name 'InitialRelationshipIds')
            $baselineVersionValue = Get-SafeProperty -InputObject $displayItem -Name 'InitialRelationshipVersions'
            $baselineVersions = [object[]] @()

            if ($null -ne $baselineVersionValue) {
                $baselineVersions = [object[]] @($baselineVersionValue)
            }

            $detailLines = [System.Collections.Generic.List[string]]::new()
            $detailLines.Add((& $formatLine 'Zustand:' $presentation.StateText 18))

            if (-not [string]::IsNullOrWhiteSpace($itemTemplateId)) {
                $desiredVersion = Get-SafeProperty -InputObject $displayItem -Name 'DesiredVersion'
                $knownBaselineVersions = @($baselineVersions | Where-Object { $null -ne $_ })
                $fromText = if ($baselineIds.Count -eq 0) {
                    'Keine aktive Beziehung'
                }
                elseif ($knownBaselineVersions.Count -eq 0) {
                    'unbekannt'
                }
                else {
                    @($knownBaselineVersions | ForEach-Object { [string] $_ }) -join ', '
                }
                $versionText = if ($null -ne $desiredVersion) {
                    "$fromText $versionArrow $desiredVersion"
                }
                elseif ($baselineIds.Count -gt 0) {
                    $fromText
                }
                else {
                    "$fromText $versionArrow nicht lesbar"
                }
                $detailLines.Add((& $formatLine 'Version:' $versionText 18))
            }

            $initialRequestState = [string] (
                Get-SafeProperty -InputObject $displayItem -Name 'InitialRequestState'
            )
            $planRequestState = [string] (Get-SafeProperty -InputObject $displayItem -Name 'RequestState')

            if ([string]::IsNullOrWhiteSpace($planRequestState)) {
                $planRequestState = $initialRequestState
            }

            if (
                -not [string]::IsNullOrWhiteSpace($planRequestState) -and
                (-not [string]::IsNullOrWhiteSpace($itemTemplateId) -or $planRequestState -ne 'None')
            ) {
                $detailLines.Add((& $formatLine 'Requestzustand:' $planRequestState 18))
            }

            $detailLines.Add((& $formatLine 'Aktion:' $presentation.ActionText 18))
            $planRequestId = [string] (Get-SafeProperty -InputObject $displayItem -Name 'RequestId')

            if (-not [string]::IsNullOrWhiteSpace($planRequestId)) {
                $requestText = $planRequestId
                $snapshotVersion = Get-SafeProperty -InputObject $displayItem -Name 'RequestSnapshotVersion'

                if ($null -ne $snapshotVersion) {
                    $requestText += " | Snapshot-Version $snapshotVersion"
                }

                if ([string] (Get-SafeProperty -InputObject $displayItem -Name 'State') -eq 'Accepted_Unverified') {
                    $requestText += ' | bereits angenommen'
                }

                $detailLines.Add((& $formatLine 'Request:' $requestText 18))
            }

            if ($baselineIds.Count -gt 0) {
                $evidenceParameters = @{
                    RelationshipId      = $baselineIds
                    RelationshipVersion = $baselineVersions
                }
                $relationshipText = Format-GovernanceRelationshipEvidence @evidenceParameters
                $detailLines.Add((& $formatLine 'Beziehung:' $relationshipText 18))
            }

            if ($presentation.Blocked) {
                $detailLines.Add((& $formatLine 'Grund:' $presentation.BlockReason 18))

                foreach ($blockDiagnostic in @(Get-SafeArray -InputObject $displayItem -Name 'Diagnostics')) {
                    $detailLines.Add((& $formatLine 'Diagnose:' ([string] $blockDiagnostic) 18))
                }

                $detailLines.Add((& $formatLine 'Nächster Schritt:' $presentation.Recommendation 18))
            }
            elseif ($presentation.Category -eq 'Ausgeschlossen') {
                $excludedReason = ([string] (Get-SafeProperty -InputObject $displayItem -Name 'Reason')).Trim()
                $excludedText = ('Ausgeschlossen, kein Fehler. ' + $excludedReason).Trim()
                $detailLines.Add((& $formatLine 'Hinweis:' $excludedText 18))
            }
            elseif ($presentation.Category -in @('Nur Bereinigung', 'Nur Onboarding')) {
                $infoReason = ([string] (Get-SafeProperty -InputObject $displayItem -Name 'Reason')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($infoReason)) {
                    $detailLines.Add((& $formatLine 'Grund:' $infoReason 18))
                }

                $detailLines.Add((& $formatLine 'Nächster Schritt:' $presentation.Recommendation 18))
            }

            # Request-Historie: nur Zähler, relevante IDs und Hinweise; Einzelrequests erscheinen nur mit -Diagnostic.
            $historyRecords = @(Get-SafeArray -InputObject $displayItem -Name 'AcceptedRequestHistory')
            $historyCounts = [ordered]@{
                Accepted       = [int] (Get-SafeProperty -InputObject $displayItem -Name 'AcceptedRequestCount' -Default 0)
                Pending        = @(Get-SafeArray -InputObject $displayItem -Name 'PendingRequests').Count
                Conflicting    = @(Get-SafeArray -InputObject $displayItem -Name 'ConflictingPendingRequests').Count
                Awaiting       = @(
                    $historyRecords |
                        Where-Object { [string] $_.LifecycleState -eq 'AcceptedAwaitingVerification' }
                ).Count
                Rejected       = @(Get-SafeArray -InputObject $displayItem -Name 'RejectedRequestHistory').Count
                Expired        = @(Get-SafeArray -InputObject $displayItem -Name 'ExpiredRequestHistory').Count
                OtherCompleted = @(Get-SafeArray -InputObject $displayItem -Name 'OtherCompletedRequestHistory').Count
                Unknown        = @(Get-SafeArray -InputObject $displayItem -Name 'UnknownStatusRequests').Count
            }
            $historyDetailLines = [System.Collections.Generic.List[string]]::new()
            $historyPresent = (
                $historyCounts.Accepted + $historyCounts.Rejected + $historyCounts.Expired +
                $historyCounts.OtherCompleted + $historyCounts.Unknown
            ) -gt 0

            if (-not [string]::IsNullOrWhiteSpace($itemTemplateId) -and $historyPresent) {
                $detailLines.Add('')
                $detailLines.Add('REQUEST-HISTORIE')
                $detailLines.Add('----------------')
                $detailLines.Add((& $formatLine 'Angenommene historische Requests:' $historyCounts.Accepted 34))
                $detailLines.Add((& $formatLine 'Aktuell ausstehende Requests:' $historyCounts.Pending 34))

                foreach ($optionalHistoryCounter in @(
                        @{ Label = 'Widersprüchlich ausstehend:'; Value = $historyCounts.Conflicting }
                        @{ Label = 'Davon Verifikation ausstehend:'; Value = $historyCounts.Awaiting }
                        @{ Label = 'Abgelehnte Requests:'; Value = $historyCounts.Rejected }
                        @{ Label = 'Abgelaufene Requests:'; Value = $historyCounts.Expired }
                        @{ Label = 'Sonstige abgeschlossene Requests:'; Value = $historyCounts.OtherCompleted }
                        @{ Label = 'Unbekannter Status:'; Value = $historyCounts.Unknown }
                    )) {
                    if ([int] $optionalHistoryCounter.Value -gt 0) {
                        $detailLines.Add((& $formatLine $optionalHistoryCounter.Label $optionalHistoryCounter.Value 34))
                    }
                }

                $sortedHistory = @(
                    $historyRecords |
                        Sort-Object -Descending -Property @{
                            Expression = {
                                if ($null -ne $_.CreatedDateTime) {
                                    [DateTime] $_.CreatedDateTime
                                }
                                else {
                                    [DateTime]::MinValue
                                }
                            }
                        }
                )
                $historyIds = @(
                    $sortedHistory |
                        ForEach-Object { [string] $_.RequestId } |
                        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
                )

                if ($historyIds.Count -gt 0) {
                    $historyIdLimit = 5
                    $shownIds = @($historyIds | Select-Object -First $historyIdLimit) -join ', '

                    if ($historyIds.Count -gt $historyIdLimit) {
                        $shownIds += " (+$($historyIds.Count - $historyIdLimit) weitere)"
                    }

                    $detailLines.Add((& $formatLine 'Angenommene Request-IDs:' $shownIds 34))
                }

                foreach ($historyNote in @(Get-SafeArray -InputObject $displayItem -Name 'RequestHistoryNotes')) {
                    $detailLines.Add((& $formatLine 'Hinweis:' ([string] $historyNote) 34))
                }

                foreach ($historyRecord in $sortedHistory) {
                    $createdText = if ($null -ne $historyRecord.CreatedDateTime) {
                        ([DateTime] $historyRecord.CreatedDateTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                    }
                    else {
                        'unbekannt'
                    }
                    $recordVersionText = Get-VersionText -Value $historyRecord.PolicyTemplateVersion
                    $recordText = (
                        "Request $($historyRecord.RequestId) | Version $recordVersionText | erstellt $createdText | " +
                        "$($historyRecord.LifecycleState) | $($historyRecord.LifecycleCorrelation)"
                    )

                    if ($null -ne $historyRecord.AcceptedDateTime) {
                        $acceptedText = ([DateTime] $historyRecord.AcceptedDateTime).ToUniversalTime().ToString(
                            'yyyy-MM-ddTHH:mm:ssZ'
                        )
                        $recordText += " | angenommen $acceptedText"
                    }
                    $linkedIds = @($historyRecord.CorrelatedRelationshipIds | Where-Object { $_ })
                    $possibleIds = @($historyRecord.CandidateRelationshipIds | Where-Object { $_ })

                    if ($linkedIds.Count -gt 0) {
                        $recordText += " | Beziehung: $($linkedIds -join ', ')"
                    }
                    elseif ($possibleIds.Count -gt 0) {
                        $recordText += " | Mögliche Beziehungen: $($possibleIds -join ', ')"
                    }

                    $historyDetailLines.Add($recordText)
                }
            }

            Write-Log -Message ''
            Write-Log -Indent 2 -Message "$itemMarker $(Format-GovernanceMaintenanceItemLabel -Item $displayItem)"

            foreach ($detailLine in $detailLines) {
                Write-Log -Indent 2 -Message ($detailPrefix + $detailLine)
            }

            foreach ($historyDetailLine in $historyDetailLines) {
                Write-Log -Indent 2 -Detail -Message ($detailPrefix + $historyDetailLine)
            }
        }
    }

    $planConsistent = [bool] (Get-SafeProperty -InputObject $Consistency -Name 'Consistent' -Default $true)

    if ($null -ne $Consistency -and -not $planConsistent) {
        Write-Log -Message ''
        Write-Log -Level ERROR -Message 'PLAN-KONSISTENZPRÜFUNG FEHLGESCHLAGEN'
        Write-Log -Message '-------------------------------------'
        Write-Log -Message 'Die angezeigten Elemente stimmen nicht mit den Plan-Zählern überein.'
        Write-Log -Message (
            'Es wird keine Bestätigung angeboten, kein Member angemeldet und keine Graph-Schreibanforderung gesendet.'
        )

        foreach ($consistencyDiagnostic in @(Get-SafeArray -InputObject $Consistency -Name 'Diagnostics')) {
            Write-Log -Indent 1 -Message ([string] $consistencyDiagnostic)
        }
    }
}

function Format-GovernanceMaintenanceItemLabel {
    <#
    .SYNOPSIS
    Liefert die Template-Bezeichnung eines Update-Items für Plan- und Ergebnisdarstellung von Option [5].

    .DESCRIPTION
    Diese reine Präsentationshilfe verwendet den Template-Anzeigenamen und ersatzweise die Template-ID. Items ohne
    Template-Bezug, etwa Konfigurations-, Bewertungs- oder Onboarding-Items, werden als Member-Ebene bezeichnet. Es wird
    kein Name abgeleitet oder geraten, kein Objekt verändert und Microsoft Graph nicht aufgerufen.

    .PARAMETER Item
    Update-Item aus dem Aktualisierungsplan oder -ergebnis.

    .OUTPUTS
    System.String.

    .NOTES
    Verwaiste Beziehungen ohne Template-Namen werden mit ihrer Policy-Template-ID angezeigt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $itemLabel = ([string] (Get-SafeProperty -InputObject $Item -Name 'TemplateDisplayName')).Trim()

    if ([string]::IsNullOrWhiteSpace($itemLabel)) {
        $itemLabel = ([string] (Get-SafeProperty -InputObject $Item -Name 'TemplateId')).Trim()
    }

    if ([string]::IsNullOrWhiteSpace($itemLabel)) {
        $itemLabel = 'Member-Ebene'
    }

    return $itemLabel
}

function Format-GovernanceRelationshipEvidence {
    <#
    .SYNOPSIS
    Formatiert Beziehungs-IDs mit ihren Versionen für Plan- und Ergebnisdarstellung von Option [5].

    .DESCRIPTION
    Diese reine Präsentationshilfe kombiniert bereits erfasste Beziehungs-IDs und Versionen positionsgleich zu
    "ID | Version n". Fehlt eine Version, erscheint nur die ID; fehlen alle IDs, wird der übergebene Leertext geliefert.
    Die Funktion verändert keine Evidenz und ruft Microsoft Graph nicht auf.

    .PARAMETER RelationshipId
    Beziehungs-IDs in der Reihenfolge ihrer Erfassung.

    .PARAMETER RelationshipVersion
    Positionsgleiche Snapshot-Versionen; einzelne Werte dürfen $null sein.

    .PARAMETER EmptyText
    Text, wenn keine Beziehungs-ID vorliegt.

    .OUTPUTS
    System.String.

    .NOTES
    Mehrere Beziehungen werden mit Semikolon getrennt und nie zusammengefasst.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $RelationshipId = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $RelationshipVersion = @(),

        [string] $EmptyText = 'Keine'
    )

    $evidenceIds = @($RelationshipId)
    $evidenceVersions = @($RelationshipVersion)
    $evidenceTexts = [System.Collections.Generic.List[string]]::new()

    for ($evidenceIndex = 0; $evidenceIndex -lt $evidenceIds.Count; $evidenceIndex++) {
        $evidenceId = [string] $evidenceIds[$evidenceIndex]

        if ([string]::IsNullOrWhiteSpace($evidenceId)) {
            continue
        }

        $evidenceVersion = if ($evidenceIndex -lt $evidenceVersions.Count) {
            $evidenceVersions[$evidenceIndex]
        }
        else {
            $null
        }

        if ($null -eq $evidenceVersion -or [string]::IsNullOrWhiteSpace([string] $evidenceVersion)) {
            $evidenceTexts.Add($evidenceId)
        }
        else {
            $evidenceTexts.Add("$evidenceId | Version $evidenceVersion")
        }
    }

    if ($evidenceTexts.Count -eq 0) {
        return $EmptyText
    }

    return ($evidenceTexts.ToArray() -join '; ')
}

function Get-GovernanceMaintenanceTransitionLabel {
    <#
    .SYNOPSIS
    Übersetzt einen TransitionType der sichtbaren Option [5] in die deutsche Operatorbezeichnung.

    .DESCRIPTION
    Diese reine Präsentationsfunktion bildet die darstellenden TransitionType-Werte auf feste deutsche Texte ab. Sie
    verändert weder Ergebnis noch Verifikationsregel und ruft Microsoft Graph nicht auf. Ein leerer Wert bedeutet, dass
    das Item in diesem Lauf nicht ausgeführt wurde; unbekannte Werte werden als nicht verifiziert ausgewiesen.

    .PARAMETER TransitionType
    InPlaceUpdated, CreatedNewRelationship, ReplacedRelationship, Unchanged, DuplicateFinalRelationships oder Unverified.

    .OUTPUTS
    System.String.

    .NOTES
    Die Bezeichnung ist rein informativ; die Erfolgsentscheidung bleibt bei Confirm-GovernanceMaintenanceUpdate.
    #>
    param(
        [AllowEmptyString()]
        [string] $TransitionType = ''
    )

    switch ($TransitionType) {
        'InPlaceUpdated' { return 'Im vorhandenen Beziehungsobjekt aktualisiert' }
        'CreatedNewRelationship' { return 'Neue Beziehung erstellt' }
        'ReplacedRelationship' { return 'Beziehung ersetzt' }
        'Unchanged' { return 'Keine Änderung festgestellt' }
        'DuplicateFinalRelationships' { return 'Mehrere aktive Endbeziehungen festgestellt' }
        'Unverified' { return 'Übergang nicht verifiziert' }
    }

    if ([string]::IsNullOrWhiteSpace($TransitionType)) {
        return 'Nicht ausgeführt'
    }

    return 'Übergang nicht verifiziert'
}

function Write-GovernanceMaintenanceUpdateSummary {
    <#
    .SYNOPSIS
    Rendert das finale normalisierte Ergebnis von sichtbarer Option [5].

    .DESCRIPTION
    Diese reine Präsentationsfunktion aggregiert Memberstatus, Creation, Acceptance, Verification, Pending und Blocker
    über Get-GovernanceMaintenanceUpdateOverview. Blockierte Member und blockierte Elemente werden getrennt gezählt;
    ausgeschlossene OtherGroup-Elemente erscheinen getrennt als Ausgeschlossene Elemente und nie als Fehler. Jeder
    ausgeführte Beziehungsübergang wird mit Ausgangs- und Endbeziehung, Versionen und TransitionType angezeigt; jedes
    blockierte Element mit Identität, Template, strukturiertem Grund, Diagnose und nächstem Schritt. Rohobjekte werden
    nicht ausgegeben. Jede Mitgliedszeile verwendet den konfigurierten Anzeigenamen und den FQDN ohne Duplikat.

    .PARAMETER Result
    Finale Ergebnisse aus Invoke-GovernanceMaintenanceUpdate.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Empfehlungen verweisen auf [1], [3], [4], [5] und den künftig verfügbaren Cleanup-Bereich [6]. Die
    Übergangsbezeichnungen ändern keine Verifikationsregel.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceMaintenanceUpdateOverview -Result $Result
    $formatLine = {
        param(
            [string] $Label,

            [AllowNull()]
            [object] $Value,

            [int] $Width
        )

        $Label.PadRight([Math]::Max($Width, $Label.Length + 1)) + [string] $Value
    }
    Write-Log -Message ''
    Write-Log -Message 'AKTUALISIERUNGSERGEBNIS'
    Write-Log -Message '-----------------------'
    Write-Log -Message "Verarbeitete Member:        $($overview.ProcessedMembers)"
    Write-Log -Message "Aktualisiert:               $($overview.UpdatedMembers)"
    Write-Log -Message "Bereits aktuell:            $($overview.CurrentMembers)"
    Write-Log -Message "Teilweise aktualisiert:     $($overview.PartiallyUpdatedMembers)"
    Write-Log -Message "Genehmigung ausstehend:     $($overview.PendingApprovalMembers)"
    Write-Log -Message "Übersprungen:               $($overview.SkippedMembers)"
    Write-Log -Message "Blockierte Member:          $($overview.BlockedMembers)"
    Write-Log -Message "Fehlgeschlagen:             $($overview.FailedMembers)"
    Write-Log -Message ''
    Write-Log -Message "Updates erforderlich:       $($overview.UpdatesRequired)"
    Write-Log -Message "Requests gefunden:          $($overview.PendingRequestsFound)"
    Write-Log -Message "Requests erstellt:          $($overview.RequestsCreated)"
    Write-Log -Message "Request-Erstellung fehlgeschlagen: $($overview.RequestCreationFailed)"
    Write-Log -Message "Requests angenommen:        $($overview.RequestsAccepted)"
    Write-Log -Message "Requests übersprungen:      $($overview.RequestsSkipped)"
    Write-Log -Message "Annahme fehlgeschlagen:      $($overview.RequestAcceptanceFailed)"
    Write-Log -Message "Beziehungen verifiziert:    $($overview.RelationshipsVerified)"
    Write-Log -Message "Verifizierung fehlgeschlagen: $($overview.RelationshipVerificationFailed)"
    Write-Log -Message "Weiterhin ausstehend:       $($overview.RequestsStillPending)"
    Write-Log -Message "Blockierte Elemente:        $($overview.BlockedItems)"

    if ([int] (Get-SafeProperty -InputObject $overview -Name 'ExcludedItems' -Default 0) -gt 0) {
        Write-Log -Message "Ausgeschlossene Elemente:   $($overview.ExcludedItems)"
    }

    if ($overview.AcceptedUnverified -gt 0) {
        Write-Log -Message "Angenommen, noch unbestätigt: $($overview.AcceptedUnverified)"
    }

    if (@($overview.MemberRows).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'MEMBER-ÜBERSICHT'
        Write-Log -Message '----------------'

        for ($index = 0; $index -lt @($overview.MemberRows).Count; $index++) {
            $row = @($overview.MemberRows)[$index]
            $identity = Format-GovernanceMemberIdentity -Identity $row
            $excludedSuffix = ''

            if ([int] (Get-SafeProperty -InputObject $row -Name 'ExcludedItems' -Default 0) -gt 0) {
                $excludedSuffix = " | Ausgeschlossen $($row.ExcludedItems)"
            }

            Write-Log -Message "[$($index + 1)] $identity | $($row.Status)"
            Write-Log -Indent 1 -Message (
                "Updates $($row.UpdatesRequired) | Verifiziert $($row.RelationshipsVerified) | " +
                "Ausstehend $($row.RequestsStillPending) | Blockierte Elemente $($row.BlockedItems)$excludedSuffix"
            )

            if (-not [string]::IsNullOrWhiteSpace([string] $row.Error)) {
                Write-Log -Indent 1 -Message "Fehler: $(Protect-SensitiveText -Value $row.Error)"
            }
        }
    }

    $transitionRows = @(Get-SafeArray -InputObject $overview -Name 'Transitions')

    if ($transitionRows.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'BEZIEHUNGSÜBERGANG'
        Write-Log -Message '------------------'

        for ($transitionIndex = 0; $transitionIndex -lt $transitionRows.Count; $transitionIndex++) {
            $transitionRow = $transitionRows[$transitionIndex]
            $baselineParameters = @{
                RelationshipId      = @($transitionRow.InitialRelationshipIds)
                RelationshipVersion = @($transitionRow.InitialRelationshipVersions)
                EmptyText           = 'Keine'
            }
            $finalParameters = @{
                RelationshipId      = @($transitionRow.FinalRelationshipIds)
                RelationshipVersion = @($transitionRow.FinalRelationshipVersions)
                EmptyText           = 'Keine verifizierte Endbeziehung'
            }
            $targetVersion = if ($null -ne $transitionRow.DesiredVersion) {
                [string] $transitionRow.DesiredVersion
            }
            else {
                'nicht lesbar'
            }
            Write-Log -Message ''
            Write-Log -Message (
                "[$($transitionIndex + 1)] " +
                (& $formatLine 'Member:' (Format-GovernanceMemberIdentity -Identity $transitionRow) 20)
            )
            Write-Log -Indent 2 -Message (
                & $formatLine 'Template:' (Format-GovernanceMaintenanceItemLabel -Item $transitionRow) 20
            )
            Write-Log -Indent 2 -Message (& $formatLine 'Zielversion:' $targetVersion 20)
            Write-Log -Indent 2 -Message (
                & $formatLine 'Ausgangsbeziehung:' (Format-GovernanceRelationshipEvidence @baselineParameters) 20
            )
            Write-Log -Indent 2 -Message (
                & $formatLine 'Endbeziehung:' (Format-GovernanceRelationshipEvidence @finalParameters) 20
            )
            Write-Log -Indent 2 -Message (
                & $formatLine 'Übergang:' (
                    Get-GovernanceMaintenanceTransitionLabel -TransitionType ([string] $transitionRow.TransitionType)
                ) 20
            )
        }
    }

    $blockedRows = @(Get-SafeArray -InputObject $overview -Name 'BlockedItemDetails')

    if ($blockedRows.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'BLOCKIERTE ELEMENTE'
        Write-Log -Message '-------------------'

        for ($blockedIndex = 0; $blockedIndex -lt $blockedRows.Count; $blockedIndex++) {
            $blockedRow = $blockedRows[$blockedIndex]
            Write-Log -Message ''
            Write-Log -Message (
                "[$($blockedIndex + 1)] $(Format-GovernanceMemberIdentity -Identity $blockedRow) | " +
                (Format-GovernanceMaintenanceItemLabel -Item $blockedRow)
            )
            Write-Log -Indent 2 -Message (& $formatLine 'Zustand:' $blockedRow.StateText 18)
            $blockedRequestState = [string] (Get-SafeProperty -InputObject $blockedRow -Name 'RequestState')

            if ([string]::IsNullOrWhiteSpace($blockedRequestState)) {
                $blockedRequestState = [string] $blockedRow.InitialRequestState
            }

            if (
                -not [string]::IsNullOrWhiteSpace($blockedRequestState) -and
                $blockedRequestState -ne 'None'
            ) {
                Write-Log -Indent 2 -Message (& $formatLine 'Requestzustand:' $blockedRequestState 18)
            }

            Write-Log -Indent 2 -Message (& $formatLine 'Grund:' $blockedRow.Reason 18)

            foreach ($blockedDiagnostic in @($blockedRow.Diagnostics | Where-Object { $null -ne $_ })) {
                Write-Log -Indent 2 -Message (& $formatLine 'Diagnose:' ([string] $blockedDiagnostic) 18)
            }

            Write-Log -Indent 2 -Message (& $formatLine 'Nächster Schritt:' $blockedRow.Recommendation 18)
        }
    }

    Write-Log -Message ''
    Write-Log -Message 'NÄCHSTE SCHRITTE'
    Write-Log -Message '----------------'

    if (
        $overview.PendingApprovalMembers -gt 0 -or
        $overview.RequestsStillPending -gt 0 -or
        $overview.AcceptedUnverified -gt 0
    ) {
        Write-Log -Message 'Option [5] erneut ausführen, um gültige ausstehende Requests oder Verifikationen fortzusetzen.'
    }

    if (
        $overview.RequestCreationFailed -gt 0 -or
        $overview.RequestAcceptanceFailed -gt 0 -or
        $overview.RelationshipVerificationFailed -gt 0
    ) {
        Write-Log -Message 'Fehlgeschlagene Schritte anhand der Diagnose prüfen und Option [5] danach erneut ausführen.'
    }

    if (
        @(
            $overview.Items |
                Where-Object {
                    [string] $_.State -eq 'OnboardingOnly'
                }
        ).Count -gt 0
    ) {
        Write-Log -Message 'Option [1] für Initial- oder ausstehendes Onboarding verwenden.'
    }

    if (
        @(
            $overview.Items |
                Where-Object {
                    [string] $_.State -eq 'CleanupOnly'
                }
        ).Count -gt 0
    ) {
        Write-Log -Message 'Orphan/Empty bleibt unverändert; Option [6] Remove-GovernanceRelationshipCandidate verwenden.'
    }

    if ([int] (Get-SafeProperty -InputObject $overview -Name 'ExcludedItems' -Default 0) -gt 0) {
        Write-Log -Message 'Ausgeschlossene OtherGroup-Elemente sind kein Fehler und bleiben durch Option [5] unverändert.'
    }

    if ($overview.FailedMembers -gt 0 -or $overview.BlockedItems -gt 0) {
        Write-Log -Message 'Diagnosen und blockierte Elemente vor einem erneuten Lauf prüfen.'
    }

    if (
        $overview.UpdatesRequired -eq 0 -and
        $overview.RequestsStillPending -eq 0 -and
        $overview.FailedMembers -eq 0 -and
        $overview.BlockedItems -eq 0
    ) {
        Write-Log -Message 'Es sind keine fehlenden oder veralteten Beziehungen zu aktualisieren.'
    }
}

function Write-GovernanceRequestCreationSummary {
    <#
    .SYNOPSIS
    Zeigt getrennte Member-, Missing-, Stale-, Pending- und Request-Erstellungszahlen der Operation [6] an.

    .DESCRIPTION
    Diese reine Konsolenfunktion verwendet Get-GovernanceRequestCreationOverview. Bereits bestehende PendingRequest-
    Objekte, neu angelegte Requests und fehlgeschlagene Erstellungen werden nicht miteinander vermischt. Die
    nächste-Schritt-Zeile verwendet RequestsStillPending nur dort, wo ein vorhandener oder neu angelegter Requeststatus
    tatsächlich als pending vorlag. Kein zusätzlicher Graph-Aufruf und kein automatischer Wechsel zu Option [7] erfolgt.

    .PARAMETER Result
    Strukturierte Ergebnisse aus Invoke-StandaloneRequestCreation.

    .OUTPUTS
    Kein Rückgabewert. Schreibt Gesamt-, Member- und Next-step-Zeilen über Write-Log.

    .NOTES
    Ein verarbeiteter Member ist niemals zugleich ein erstellter Request.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceRequestCreationOverview -Result $Result
    Write-Log -Message ''
    Write-Log -Message 'REQUEST-ZUSAMMENFASSUNG'
    Write-Log -Message '-----------------------'
    Write-Log -Message "Verarbeitete Member:          $($overview.ProcessedMembers)"
    Write-Log -Message "Erfolgreich verarbeitet:      $($overview.SuccessfulMembers)"
    Write-Log -Message "Fehlgeschlagene Member:        $($overview.FailedMembers)"
    Write-Log -Message ''
    Write-Log -Message "Missing erkannt:               $($overview.Missing)"
    Write-Log -Message "Stale erkannt:                 $($overview.Stale)"
    Write-Log -Message "Bereits ausstehend:            $($overview.ExistingPending)"
    Write-Log -Message "Requests erforderlich:         $($overview.RequestsRequired)"
    Write-Log -Message "Requests erstellt:             $($overview.RequestsCreated)"
    Write-Log -Message "Requests fehlgeschlagen:       $($overview.RequestsFailed)"
    Write-Log -Message ''
    Write-Log -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        $memberText = [string] $row.Member

        if ([int] $row.Required -eq 0) {
            $pendingSuffix = if ([int] $row.StillPending -gt 0) {
                " | Bereits ausstehend $($row.StillPending)"
            }
            else {
                ''
            }
            Write-Log -Message "$memberText | Keine Request-Erstellung erforderlich$pendingSuffix"
            continue
        }

        Write-Log -Message (
            "$memberText | Missing $($row.Missing) | Stale $($row.Stale) | " +
            "Bereits ausstehend $($row.ExistingPending) | Erstellt $($row.Created) | Fehlgeschlagen $($row.Failed)"
        )
    }

    if ([int] $overview.RequestsStillPending -gt 0) {
        Write-Log -Message ''
        Write-Log -Message 'NÄCHSTER SCHRITT'
        Write-Log -Message '----------------'
        Write-Log -Message (
            "$($overview.RequestsStillPending) ausstehende Governance-Requests können mit Option [7] " +
            'angenommen und überprüft werden.'
        )
    }
}

function Write-GovernanceRequestAcceptanceSummary {
    <#
    .SYNOPSIS
    Zeigt getrennte Request-Annahme-, Ablehnungs-, Fehler-, Verifikations- und Pending-Zahlen der Option [7] an.

    .DESCRIPTION
    Diese reine Konsolenfunktion aggregiert Get-GovernanceRequestAcceptanceOverview. Gefundene Requests, Operator-
    Ablehnungen, technische Annahmefehler, erfolgreich angenommene Relationships, fehlgeschlagene Verifikationen und
    weiterhin ausstehende Requests bleiben getrennt. Abgelehnte Requests sind weiterhin Teil des tatsächlichen
    Pending-Bestands. Es erfolgt keine automatische Fortsetzung oder zusätzliche Graph-Abfrage.

    .PARAMETER Result
    Strukturierte Ergebnisse aus Invoke-StandaloneRequestAcceptance.

    .OUTPUTS
    Kein Rückgabewert. Schreibt Gesamt- und Memberübersicht über Write-Log.

    .NOTES
    Die einzelne Bestätigung und das vorhandene Ja-alle-Verhalten werden nicht verändert.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceRequestAcceptanceOverview -Result $Result
    Write-Log -Message ''
    Write-Log -Message 'ANNAHME-ZUSAMMENFASSUNG'
    Write-Log -Message '-----------------------'
    Write-Log -Message "Verarbeitete Member:          $($overview.ProcessedMembers)"
    Write-Log -Message "Erfolgreich verarbeitet:      $($overview.SuccessfulMembers)"
    Write-Log -Message "Fehlgeschlagene Member:        $($overview.FailedMembers)"
    Write-Log -Message ''
    Write-Log -Message "Requests gefunden:            $($overview.RequestsFound)"
    Write-Log -Message "Angenommen:                   $($overview.RequestsAccepted)"
    Write-Log -Message "Übersprungen:                 $($overview.RequestsSkipped)"
    Write-Log -Message "Annahme fehlgeschlagen:        $($overview.RequestAcceptanceFailed)"
    Write-Log -Message "Erfolgreich verifiziert:       $($overview.RelationshipsVerified)"
    Write-Log -Message "Verifizierung fehlgeschlagen: $($overview.RelationshipVerificationFailed)"
    Write-Log -Message "Weiterhin ausstehend:         $($overview.RequestsStillPending)"
    Write-Log -Message ''
    Write-Log -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        Write-Log -Message (
            "$($row.Member) | Gefunden $($row.RequestsFound) | Angenommen $($row.RequestsAccepted) | " +
            "Übersprungen $($row.RequestsSkipped) | Fehlgeschlagen $($row.RequestAcceptanceFailed) | " +
            "Verifiziert $($row.RelationshipsVerified) | Ausstehend $($row.RequestsStillPending)"
        )
    }
}

function Get-SnapshotAssignment {
    <#
    .SYNOPSIS
    Extrahiert Rollennamen sowie Gruppenname und Gruppen-ID aus den Rollenzuweisungen eines Policy-Snapshots.

    .DESCRIPTION
    Diese reine Aufbereitungsfunktion bereitet die delegierten Rollenzuweisungen eines Governance-Requests für die
    Vorschau vor der Annahme im Member-Tenant auf. Sie arbeitet ausschließlich auf dem im Speicher vorliegenden
    Snapshot-Objekt, ruft Microsoft Graph nicht auf und verändert keinen Zustand. Fehlt ein Rollenname, verwendet sie
    ersatzweise die Rollen-ID.

    .PARAMETER Snapshot
    Das policySnapshot-Objekt eines Governance-Requests. Darf $null sein.

    .OUTPUTS
    PSCustomObject je Rollenzuweisung mit RoleNames, GroupName und GroupId.

    .NOTES
    Aufrufer fassen das Ergebnis in @(...) ein, um bei null oder einer Zuweisung ein Array zu erhalten.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    # Jede delegierte Rollenzuweisung in Rollennamen und Master-Gruppenangaben zerlegen.
    foreach ($roleAssignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        $group = Get-SafeProperty -InputObject $roleAssignment -Name 'group'
        $roleNames = @(
            foreach ($role in @(Get-SafeArray -InputObject $roleAssignment -Name 'roleTemplates')) {
                $roleTitle = [string] (Get-SafeProperty -InputObject $role -Name 'name')

                if ($roleTitle) { $roleTitle } else { [string] (Get-SafeProperty -InputObject $role -Name 'id') }
            }
        )
        $groupName = ([string] (Get-SafeProperty -InputObject $roleAssignment -Name 'groupDisplayName')).Trim()

        if (-not $groupName) {
            $groupName = ([string] (Get-SafeProperty -InputObject $group -Name 'displayName')).Trim()
        }

        [pscustomobject]@{
            RoleNames = $roleNames
            GroupName = $groupName
            GroupId   = ([string] (Get-SafeProperty -InputObject $group -Name 'id')).Trim()
        }
    }
}

function Get-SnapshotGroupText {
    <#
    .SYNOPSIS
    Formatiert die Master-Gruppe einer Snapshot-Rollenzuweisung lesbar für Konsole und Logdatei.

    .DESCRIPTION
    Diese reine Formatierungsfunktion stellt sicher, dass bei der Request-Vorschau vor der Annahme im Member-Tenant
    niemals eine leere Gruppenbezeichnung erscheint: Sie liefert den Anzeigenamen (optional mit ID), ersatzweise die
    reine Gruppen-ID oder den Platzhalter (unbekannt). Sie führt keinen Microsoft-Graph-Aufruf aus und verändert keine
    Daten.

    .PARAMETER Assignment
    Ein Zuweisungsobjekt aus Get-SnapshotAssignment.

    .PARAMETER NameOnly
    Gibt auf der Konsole bevorzugt nur den Anzeigenamen ohne angehängte GUID aus.

    .OUTPUTS
    System.String. Die nicht-leere Gruppenbezeichnung.

    .NOTES
    Wird von Get-RequestBoxRow (Konsole) und Write-RequestSnapshot (Logdatei) verwendet.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Assignment,

        [switch] $NameOnly
    )

    if ($Assignment.GroupName -and ($NameOnly -or -not $Assignment.GroupId)) {
        return [string] $Assignment.GroupName
    }

    if ($Assignment.GroupName) {
        return "$($Assignment.GroupName) ($($Assignment.GroupId))"
    }

    if ($Assignment.GroupId) {
        return [string] $Assignment.GroupId
    }

    return '(unbekannt)'
}

function Get-RequestBoxRow {
    <#
    .SYNOPSIS
    Erzeugt die Innenzeilen des Konsolenrahmens für die Snapshot-Prüfung vor der Annahme eines Governance Requests.

    .DESCRIPTION
    Diese reine Formatierungsfunktion baut vor dem Aufruf von Approve-GovernanceRequest im Member-Tenant die Zeilen für
    Template, gewährte Rollen je Master-Gruppe, mehrinstanzenfähige Anwendungen und den ausdrücklichen Wirkungshinweis
    auf. Sie arbeitet rein im Speicher ohne Microsoft-Graph-Aufruf und verändert keine Objekte.

    .PARAMETER Member
    Der FQDN des Member-Tenants, in dem der Request angenommen werden soll.

    .PARAMETER Request
    Das normalisierte Request-Objekt aus ConvertTo-GovernanceRequestObject.

    .PARAMETER Template
    Das zugehörige Template-Objekt mit DisplayName.

    .OUTPUTS
    System.Object[]. Zeilenobjekte mit Label, Text und Color für Get-ConsoleBox.

    .NOTES
    Macht dem Operator vor der Bestätigung transparent, welche delegierten Rollen Master001 im Member erhält.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Request,

        [Parameter(Mandatory)]
        [object] $Template
    )

    # Kopfzeile mit Template und Snapshot-Version sowie Einzelzeilen für Rollen und Anwendungen aufbauen.
    $dot = $script:ConsoleDot
    $assignments = @(Get-SnapshotAssignment -Snapshot $Request.Snapshot)
    $rows = [System.Collections.Generic.List[object]]::new()
    $rows.Add([pscustomobject]@{
            Label = 'Template'
            Text  = "$($Template.DisplayName) $dot Version $(Get-VersionText -Value $Request.Version)"
            Color = ''
        })

    foreach ($assignment in $assignments) {
        $groupText = Get-SnapshotGroupText -Assignment $assignment -NameOnly
        $rows.Add([pscustomobject]@{
                Label = 'Rolle'
                Text  = "$(@($assignment.RoleNames) -join ', ') $dot Gruppe $groupText"
                Color = ''
            })
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        $rows.Add([pscustomobject]@{
                Label = 'Anwendung'
                Text  = "$([string] (Get-SafeProperty -InputObject $application -Name 'displayName')) ($([string] (Get-SafeProperty -InputObject $application -Name 'appId')))"
                Color = ''
            })
    }

    # Abschließende Wirkungszeile abhängig davon formulieren, ob Rollen gewährt werden.
    if ($assignments.Count -gt 0) {
        $rows.Add([pscustomobject]@{
                Label = 'Wirkung'
                Text  = "Die Annahme gewährt dem Master diese Rollen im Member-Tenant ${Member}."
                Color = 'Yellow'
            })
    }
    else {
        $rows.Add([pscustomobject]@{
                Label = 'Wirkung'
                Text  = "Das Template nennt keine Rolle; die Annahme gewährt dem Master keine Rolle im Member-Tenant ${Member}."
                Color = ''
            })
    }

    return $rows.ToArray()
}

function Reset-GovernanceRequestAcceptanceConfirmation {
    <#
    .SYNOPSIS
    Setzt die Ja-alle-/Nein-keine-Auswahl für einen neuen Request-Annahmevorgang zurück.

    .DESCRIPTION
    Diese reine Konsolenstatusfunktion wird genau einmal zu Beginn von Invoke-RequestAcceptance beziehungsweise
    Invoke-GovernanceMaintenanceRequestAcceptance pro Member aufgerufen. Sie verhindert, dass eine frühere A- oder
    K-Auswahl unbeabsichtigt in einen späteren Member-Batch oder eine andere Menüoperation übernommen wird. Sie liest
    oder verändert keinen Tenant-Zustand und ruft Microsoft Graph nicht auf.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Die Wahl wirkt nur auf die aktuelle Gruppe von Governance Requests.
    #>
    param()

    $script:GovernanceRequestConfirmationMode = ''
}

function Read-GovernanceRequestAcceptanceDecision {
    <#
    .SYNOPSIS
    Fragt die Annahme eines Governance Requests mit eindeutigen deutschen Tastenkürzeln ab.

    .DESCRIPTION
    Diese Konsolenfunktion ersetzt ausschließlich die wegen der Host-Lokalisierung mehrdeutig werdende sichtbare
    ShouldProcess-Tastenleiste. Sie zeigt exakt [J] Ja, [A] Ja, alle, [N] Nein, [K] Nein, keine, [S] Anhalten und
    [?] Hilfe. A und K gelten bis zum nächsten Reset für alle weiteren Requests; S stoppt die verbleibende Verarbeitung,
    ohne PATCH auszulösen. Nicht interaktive Aufrufe fragen niemals über Read-Host oder Host.UI: Sie benötigen -Confirm:$false
    für Automatisierung. Die Funktion trifft keine Governance-Entscheidung und ruft Microsoft Graph nicht auf.

    .PARAMETER Target
    Lesbare Beschreibung von Member, Template und Request.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests. Standard ist $Host.UI.

    .OUTPUTS
    System.String: Proceed, Decline oder Stop.

    .NOTES
    Eine leere Eingabe entspricht [N] Nein; ungültige Eingaben werden ohne Tenantzugriff wiederholt.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Target,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($script:GovernanceRequestConfirmationMode -eq 'All') {
        return 'Proceed'
    }

    if ($script:GovernanceRequestConfirmationMode -eq 'None') {
        return 'Decline'
    }

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        throw (
            'Governance-Request-Annahme erfordert eine interaktive Bestätigung. Für nicht interaktive Ausführung ' +
            '-Confirm:$false verwenden.'
        )
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        foreach ($line in @(
                $Target
                '[J] Ja'
                '[A] Ja, alle'
                '[N] Nein'
                '[K] Nein, keine'
                '[S] Anhalten'
                '[?] Hilfe'
            )) {
            Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
        }

        $raw = $ui.ReadLine()
        $answer = if ($null -eq $raw) { 'N' } else { ([string] $raw).Trim().ToUpperInvariant() }

        switch ($answer) {
            '' {
                return 'Decline'
            }
            'J' {
                return 'Proceed'
            }
            'A' {
                $script:GovernanceRequestConfirmationMode = 'All'
                return 'Proceed'
            }
            'N' {
                return 'Decline'
            }
            'K' {
                $script:GovernanceRequestConfirmationMode = 'None'
                return 'Decline'
            }
            'S' {
                return 'Stop'
            }
            '?' {
                Write-Log -Message (
                    'J nimmt nur diesen Request an; A alle folgenden; N lehnt nur diesen ab; K alle folgenden ab; ' +
                    'S stoppt die weitere Annahme. Es wird ausschließlich ein bestätigter Request-PATCH gesendet.'
                )
                continue
            }
            default {
                Write-Log -Level WARN -Message "Ungültige Auswahl '$answer'. Zulässig sind J, A, N, K, S oder ?."
            }
        }
    }
}

function Write-RequestSnapshot {
    <#
    .SYNOPSIS
    Zeigt vor der Annahme eines Governance Requests den vollständigen Policy-Snapshot im Rahmen und im Protokoll an.

    .DESCRIPTION
    Diese Darstellungsfunktion wird in Invoke-RequestAcceptance (sowohl im End-to-End-Lauf als auch in
    Approve-GovernanceRelationshipRequest.ps1) vor jeder Bestätigungsabfrage im Member-Tenant aufgerufen. Sie gibt den
    Snapshot auf der Konsole als Rahmenkasten und in der Logdatei als strukturierte Klartextzeilen aus. Sie ruft
    Microsoft Graph nicht auf und verändert das Request- oder Template-Objekt nicht.

    .PARAMETER Member
    Der FQDN des Member-Tenants.

    .PARAMETER Request
    Das anzunehmende Request-Objekt aus ConvertTo-GovernanceRequestObject.

    .PARAMETER Template
    Das zugeordnete Template-Objekt mit DisplayName.

    .PARAMETER Counter
    Optionaler Positionszähler für den Rahmentitel (z. B. Template 1 von 2).

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Steht unmittelbar vor Approve-GovernanceRequest, damit die Bestätigung auf vollständiger Kenntnis des Snapshots beruht.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Request,

        [Parameter(Mandatory)]
        [object] $Template,

        [string] $Counter = ''
    )

    # Konsolenrahmen aufbauen und zusammen mit der Klartext-Hauptzeile ausgeben.
    $style = Get-ConsoleStyle
    $boxTitle = if ($Counter) { "Annahme $($script:ConsoleDot) $Counter" } else { 'Annahme' }
    $boxParameters = @{
        Title   = $boxTitle
        Row     = @(Get-RequestBoxRow -Member $Member -Request $Request -Template $Template)
        Style   = $style
        Padding = 2 + 2 * 2
    }
    $box = Get-ConsoleBox @boxParameters

    Write-Log -ConsoleLine $box.Segment -Message (
        "Snapshot des Requests $($Request.Id) für ${Member}: Template '$($Template.DisplayName)' (Version " +
        "$(Get-VersionText -Value $Request.Version)), Rollenzuweisungen: $($Request.RoleCount), " +
        "Anwendungen: $($Request.ApplicationCount)."
    )

    # Einzelne Rollenzuweisungen und Anwendungen zusätzlich als Detailzeilen für Logdatei und -Diagnostic schreiben.
    foreach ($assignment in @(Get-SnapshotAssignment -Snapshot $Request.Snapshot)) {
        Write-Log -Detail -Message (
            "  Rollenzuweisung: Gruppe $(Get-SnapshotGroupText -Assignment $assignment): " +
            (@($assignment.RoleNames) -join ', ')
        )
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        Write-Log -Detail -Message (
            "  Anwendung: $([string] (Get-SafeProperty -InputObject $application -Name 'displayName')) " +
            "($([string] (Get-SafeProperty -InputObject $application -Name 'appId')))"
        )
    }
}

function Format-Phase2Count {
    <#
    .SYNOPSIS
    Formatiert die Ergebnis- und Beendigungszähler von Phase 2 kompakt für Status- und Ergebnismeldungen.

    .DESCRIPTION
    Diese reine Formatierungsfunktion verdichtet die Zählwerte (Created, Renewed, Current, Pending, Orphans, Empty
    sowie bei Bedarf Terminated, TerminationFailed, TerminationSkipped und TerminationDeclined) zu einer einheitlichen
    Textzusammenfassung. Sie wird in Invoke-MemberPhase2 und den fokussierten Reconciliation-Skripten genutzt, führt
    keinen Microsoft-Graph-Aufruf aus und verändert die übergebene Zählstruktur nicht.

    .PARAMETER Count
    Ein IDictionary mit den numerischen Zählwerten des Laufs.

    .OUTPUTS
    System.String. Die kommagetrennte Zusammenfassung aller relevanten Zähler.

    .NOTES
    Beendigungszähler werden nur angehängt, wenn mindestens ein Beendigungswert größer als 0 ist.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    $terminated = [int] (Get-SafeProperty -InputObject $Count -Name 'Terminated' -Default 0)
    $terminationFailed = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationFailed' -Default 0)
    $terminationSkipped = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationSkipped' -Default 0)
    $terminationDeclined = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationDeclined' -Default 0)
    $text = (
        "Created $($Count.Created), Renewed $($Count.Renewed), Current $($Count.Current), Pending $($Count.Pending), " +
        "Orphans $($Count.Orphans), Empty $($Count.Empty)"
    )

    if ($terminated + $terminationFailed + $terminationSkipped + $terminationDeclined -gt 0) {
        $text += ", Terminated $terminated, TerminationFailed $terminationFailed, TerminationSkipped $terminationSkipped"
    }

    if ($terminationDeclined -gt 0) {
        $text += ", TerminationDeclined $terminationDeclined"
    }

    return $text
}

function Write-TemplatePlan {
    <#
    .SYNOPSIS
    Gibt die ermittelten verwalteten Master001-Templates und Zählwerte eines Members auf Konsole und im Log aus.

    .DESCRIPTION
    Diese Darstellungsfunktion dokumentiert in Invoke-TemplateDiscovery (und in fokussierten Abfragen) für einen
    Member-Tenant seine Tenant-Gruppe, das Präfix (Bnk, Atr oder Rss), die verwalteten Templates samt Version und
    Rollenanzahl sowie die Statistik übersprungener Templates. Sie arbeitet rein lesend auf bereits aus Master001
    geladenen Daten, ruft Microsoft Graph nicht auf und verändert keine Template-Objekte.

    .PARAMETER Member
    Der FQDN des Member-Tenants.

    .PARAMETER Group
    Der Name der zugeordneten Konfigurationsgruppe (tenantGroupBank, tenantGroupInhouse oder tenantGroupResource).

    .PARAMETER Prefix
    Das zugehörige Template-Präfix (Bnk, Atr oder Rss).

    .PARAMETER Template
    Die verwalteten Template-Objekte aus Get-ManagedTemplate.

    .PARAMETER Statistic
    Die Zählwerte (Managed, OtherGroup, UnmanagedPrefix, DefaultSkipped) aus Get-ManagedTemplate.

    .OUTPUTS
    Kein Rückgabewert. Schreibt über Write-Log.

    .NOTES
    Erzeugt die Detailtabelle ohne Format-Table, damit die Logdatei frei von Host-Steuerzeichen bleibt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [string] $Group,

        [Parameter(Mandatory)]
        [string] $Prefix,

        [object[]] $Template = @(),

        [Parameter(Mandatory)]
        [hashtable] $Statistic
    )

    # Klartexttabelle für die Logdatei (und -Diagnostic) spaltenbündig berechnen.
    $columns = @('Member', 'Group', 'Prefix', 'Template', 'Version', 'Tier', 'Assignments', 'Applications')
    $numeric = @('Version', 'Tier', 'Assignments', 'Applications')
    $rows = @(
        foreach ($item in $Template) {
            [pscustomobject]@{
                Member       = $Member
                Group        = $Group
                Prefix       = $Prefix
                Template     = [string] $item.DisplayName
                Version      = [string] $item.Version
                Tier         = [string] $item.Tier
                Assignments  = [string] $item.RoleCount
                Applications = [string] $item.ApplicationCount
            }
        }
    )

    Write-Log -Detail -Message "Template-Plan für ${Member} (Gruppe $Group, Präfix ${Prefix}); es wird nichts gesendet:"

    if ($rows.Count -gt 0) {
        $width = @{}

        foreach ($column in $columns) {
            $width[$column] = $column.Length

            foreach ($row in $rows) {
                $width[$column] = [Math]::Max($width[$column], ([string] $row.$column).Length)
            }
        }

        $formatRow = {
            param([object] $Row)

            $cells = foreach ($column in $columns) {
                $text = [string] $Row.$column

                if ($numeric -contains $column) { $text.PadLeft($width[$column]) } else { $text.PadRight($width[$column]) }
            }

            ($cells -join ' ').TrimEnd()
        }
        $headerRow = [pscustomobject]@{
            Member       = 'Member'
            Group        = 'Group'
            Prefix       = 'Prefix'
            Template     = 'Template'
            Version      = 'Version'
            Tier         = 'Tier'
            Assignments  = 'Assignments'
            Applications = 'Applications'
        }

        Write-Log -Detail -Message (& $formatRow $headerRow)
        Write-Log -Detail -Message (@($columns | ForEach-Object { '-' * $width[$_] }) -join ' ')

        foreach ($row in $rows) {
            Write-Log -Detail -Message (& $formatRow $row)
        }
    }

    Write-Log -Detail -Message (
        "Templates im Master für Präfix ${Prefix}: verwaltet: $($Statistic.Managed), " +
        "ignoriert (andere Gruppen): $($Statistic.OtherGroup), " +
        "nicht verwaltet (Name mit Präfix): $($Statistic.UnmanagedPrefix), " +
        "default übersprungen: $($Statistic.DefaultSkipped)."
    )

    # Kompakte Konsolendarstellung mit Gruppenübersicht und einer Zeile je verwaltetem Template ausgeben.
    $dot = $script:ConsoleDot
    $headParts = [System.Collections.Generic.List[string]]::new()
    $headParts.Add("$($Statistic.Managed) verwaltet")

    if ([int] $Statistic.OtherGroup -gt 0) {
        $headParts.Add("$($Statistic.OtherGroup) ignoriert (andere Gruppen)")
    }

    if ([int] $Statistic.UnmanagedPrefix -gt 0) {
        $headParts.Add("$($Statistic.UnmanagedPrefix) nicht verwaltet (Name mit Präfix)")
    }

    Write-Log -Symbol Info -Message "Template-Plan ${Member} $dot Gruppe $Group $dot Präfix ${Prefix} $dot $($headParts -join " $dot ")"

    $nameWidth = 0

    foreach ($row in $rows) {
        $nameWidth = [Math]::Max($nameWidth, ([string] $row.Template).Length)
    }

    foreach ($row in $rows) {
        $assignmentCount = [int] $row.Assignments
        $assignmentNoun = if ($assignmentCount -eq 1) { 'Zuweisung' } else { 'Zuweisungen' }
        $rowText = "$(([string] $row.Template).PadRight($nameWidth))  v$($row.Version)  $assignmentCount $assignmentNoun"
        $applicationCount = [int] $row.Applications

        if ($applicationCount -gt 0) {
            $applicationNoun = if ($applicationCount -eq 1) { 'Anwendung' } else { 'Anwendungen' }
            $rowText += " $dot $applicationCount $applicationNoun"
        }

        Write-Log -Indent 1 -Message $rowText
    }
}

# ---------------------------------------------------------------------------
# Interaktive Menü- und Operator-Darstellungsfunktionen des Toolkits
# ---------------------------------------------------------------------------

function Get-GovernanceOnboardingCandidateOverview {
    <#
    .SYNOPSIS
    Aggregiert reine Onboarding-Kandidatenzähler ohne Fachobjekte oder Tenant-Zustände zu verändern.

    .DESCRIPTION
    Diese Darstellungs-Hilfsfunktion zählt die vier Kandidatenstatus der fokussierten Master001-Discovery:
    AlreadyOnboarded, NotOnboarded, PendingOnboarding und ResolutionFailed. Sie ruft Microsoft Graph nicht auf, trifft
    keine Auswahlentscheidung und verändert die Kandidaten nicht. Der Launcher verwendet sie nur für die Überschrift
    ONBOARDING-STATUS.

    .PARAMETER Candidate
    Kandidatenobjekte aus Find-GovernanceTenantOnboardingCandidate.

    .OUTPUTS
    PSCustomObject mit ConfiguredMembers, AlreadyOnboarded, PendingOnboarding, NotOnboarded und ResolutionFailed.

    .NOTES
    Ein Member mit nur einer aktiven Beziehung zählt bereits als AlreadyOnboarded; fehlende zusätzliche Templates werden
    nicht als Onboarding-Kandidaten eingestuft.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Candidate = @()
    )

    $items = @($Candidate | Where-Object { $null -ne $_ })

    return [pscustomobject]@{
        ConfiguredMembers    = $items.Count
        AlreadyOnboarded     = @($items | Where-Object { [string] $_.Status -eq 'AlreadyOnboarded' }).Count
        PendingOnboarding    = @($items | Where-Object { [string] $_.Status -eq 'PendingOnboarding' }).Count
        NotOnboarded         = @($items | Where-Object { [string] $_.Status -eq 'NotOnboarded' }).Count
        ResolutionFailed     = @($items | Where-Object { [string] $_.Status -eq 'ResolutionFailed' }).Count
    }
}

function Write-GovernanceOnboardingCandidateSummary {
    <#
    .SYNOPSIS
    Zeigt vor jeder Auswahl die vollständige, deutsche Zusammenfassung des aktuellen Initial-Onboardings.

    .DESCRIPTION
    Diese reine Konsolenfunktion präsentiert die von der Master-only-Kandidaten-Discovery berechneten vier Zustände.
    Sie authentifiziert weder Master noch Member, ruft Microsoft Graph nicht auf und steuert keine Auswahl. Bereits
    onboardete Member und nicht auflösbare Konfigurationen bleiben sichtbar, ohne als ausführbare Kandidaten angeboten
    zu werden. Die Erläuterungszeile beschreibt ausdrücklich, dass es sich um eine Übersicht der konfigurierten Member
    und ihres aktuellen Initial-Onboarding-Status handelt.

    .PARAMETER Candidate
    Kandidatenobjekte aus Find-GovernanceTenantOnboardingCandidate.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich die ONBOARDING-STATUS-Zeilen über Write-Log.

    .NOTES
    Die Anzeige erfolgt einmal vor dem Untermenü von Option [1].
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Candidate = @()
    )

    $overview = Get-GovernanceOnboardingCandidateOverview -Candidate $Candidate
    Write-Log -Message ''
    Write-Log -Message 'ONBOARDING-STATUS'
    Write-Log -Message '-----------------'
    Write-Log -Message 'Übersicht der konfigurierten Member und ihres aktuellen Onboarding-Status'
    Write-Log -Message ''
    Write-Log -Message ("Konfigurierte Member:       $($overview.ConfiguredMembers)")
    Write-Log -Message ("Bereits onboardet:          $($overview.AlreadyOnboarded)")
    Write-Log -Message ("Onboarding ausstehend:      $($overview.PendingOnboarding)")
    Write-Log -Message ("Noch nicht onboardet:       $($overview.NotOnboarded)")
    Write-Log -Message ("Nicht auflösbar:            $($overview.ResolutionFailed)")
    Write-Log -Message ''
}

function Read-GovernanceOnboardingActionSelection {
    <#
    .SYNOPSIS
    Liest die ausschließlich für vorhandene Onboarding-Kandidaten zulässige Untermenü-Auswahl.

    .DESCRIPTION
    Diese Präsentations- und Eingabefunktion bietet nur One, All, Pending oder Back an. One wählt genau einen Kandidaten
    aus NotOnboarded oder PendingOnboarding. All verarbeitet beide Kategorien, startet also neue Initial-Onboardings und
    setzt begonnene fort. Pending verarbeitet ausschließlich PendingOnboarding und lässt neue NotOnboarded-Member
    unangetastet. Die interne Statusbenennung bleibt unverändert; die Operatoransicht erklärt die drei Mengen auf
    Deutsch. Die Funktion ruft weder AzureApiEngine noch Microsoft Graph auf und verändert keinen Kandidaten.

    .PARAMETER Candidate
    Kandidatenobjekte der aktuellen Master001-Discovery.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. One, All, Pending oder Back.

    .NOTES
    Auswahl [3] wird bei fehlendem PendingOnboarding nicht angezeigt, bleibt aber als programmatischer No-action-Wert
    rückgabefähig. AlreadyOnboarded und ResolutionFailed werden nie als ausführbare Auswahl angeboten.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Candidate,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $eligible = @($Candidate | Where-Object { [string] $_.Status -in @('NotOnboarded', 'PendingOnboarding') })
    $pending = @($eligible | Where-Object { [string] $_.Status -eq 'PendingOnboarding' })
    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-Log -Message ''
        Write-Log -Message 'ONBOARDING-AKTION AUSWÄHLEN'
        Write-Log -Message '---------------------------'
        Write-Log -Message ''
        Write-Log -Message '[1] Einzelnen Onboarding-Kandidaten auswählen' -ConsoleLine @(
            New-ConsoleSegment -Text '[1] Einzelnen Onboarding-Kandidaten auswählen'
        )
        Write-Log -Message '    Einen noch nicht onboardeten oder ausstehenden Member auswählen' -ConsoleLine @(
            New-ConsoleSegment -Text '    Einen noch nicht onboardeten oder ausstehenden Member auswählen'
        )
        Write-Log -Message '[2] Alle Onboarding-Kandidaten verarbeiten' -ConsoleLine @(
            New-ConsoleSegment -Text '[2] Alle Onboarding-Kandidaten verarbeiten'
        )
        Write-Log -Message '    Neue Onboardings starten und ausstehende Onboardings fortsetzen' -ConsoleLine @(
            New-ConsoleSegment -Text '    Neue Onboardings starten und ausstehende Onboardings fortsetzen'
        )

        if ($pending.Count -gt 0) {
            Write-Log -Message '[3] Nur ausstehende Onboardings fortsetzen' -ConsoleLine @(
                New-ConsoleSegment -Text '[3] Nur ausstehende Onboardings fortsetzen'
            )
            Write-Log -Message '    Ausschließlich bereits begonnene Onboardings fortsetzen' -ConsoleLine @(
                New-ConsoleSegment -Text '    Ausschließlich bereits begonnene Onboardings fortsetzen'
            )
        }

        Write-Log -Message '[H] Zurück zum Hauptmenü' -ConsoleLine @(
            New-ConsoleSegment -Text '[H] Zurück zum Hauptmenü'
        )
        Write-Log -Symbol Wait -Message 'Auswahl eingeben:'
        $answer = if ($null -eq ($raw = $ui.ReadLine())) { '' } else { ([string] $raw).Trim() }

        switch ($answer.ToUpperInvariant()) {
            '1' { return 'One' }
            '2' { return 'All' }
            '3' { return 'Pending' }
            'H' { return 'Back' }
        }

        Write-Log -Level WARN -Message 'Bitte eine angezeigte Onboarding-Auswahl eingeben.'
    }
}

function Read-GovernanceOnboardingMemberSelection {
    <#
    .SYNOPSIS
    Wählt genau einen Member aus der bereits validierten Onboarding-Kandidatenliste aus.

    .DESCRIPTION
    Diese reine Operator-Eingabefunktion zeigt nur NotOnboarded und PendingOnboarding an und akzeptiert ausschließlich
    eine sichtbare Nummer oder H. Interne Statuswerte bleiben im Kandidatenobjekt unverändert, werden hier aber als
    „Noch nicht onboardet“ beziehungsweise „Onboarding ausstehend“ lokalisiert. Anzeigename und FQDN dienen nur der
    Darstellung; der zurückgegebene Member kommt unverändert aus dem validierten Kandidatenobjekt. AzureApiEngine und
    Microsoft Graph werden nicht aufgerufen.

    .PARAMETER Candidate
    Aktuelle Kandidatenobjekte; nur ausführbare Zustände werden angezeigt.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Tests.

    .OUTPUTS
    PSCustomObject des ausgewählten Kandidaten oder $null bei H.

    .NOTES
    Beliebige FQDN-Eingaben und Abgleiche über Anzeigenamen sind bewusst ausgeschlossen.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Candidate,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $eligible = @($Candidate | Where-Object { [string] $_.Status -in @('NotOnboarded', 'PendingOnboarding') })

    while ($true) {
        Write-Log -Message ''
        Write-Log -Message 'ONBOARDING-KANDIDAT AUSWÄHLEN'
        Write-Log -Message '-----------------------------'

        for ($index = 0; $index -lt $eligible.Count; $index++) {
            $item = $eligible[$index]
            $statusLabel = switch ([string] $item.Status) {
                'NotOnboarded' { 'Noch nicht onboardet' }
                'PendingOnboarding' { 'Onboarding ausstehend' }
                default { [string] $item.Status }
            }
            $text = "[$($index + 1)] $($item.MemberName) | $($item.MemberTenantFqdn) | $statusLabel"
            Write-Log -Message $text -ConsoleLine @(New-ConsoleSegment -Text $text)
        }

        Write-Log -Message '[H] Zurück' -ConsoleLine @(New-ConsoleSegment -Text '[H] Zurück')
        Write-Log -Symbol Wait -Message 'Member auswählen:'
        $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
        $answer = if ($null -eq ($raw = $ui.ReadLine())) { '' } else { ([string] $raw).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }

        $position = 0

        if ([int]::TryParse($answer, [ref] $position) -and $position -ge 1 -and $position -le $eligible.Count) {
            return $eligible[$position - 1]
        }

        Write-Log -Level WARN -Message 'Bitte eine sichtbare Member-Nummer oder [H] eingeben.'
    }
}

function Write-GovernanceAlreadyOnboarded {
    <#
    .SYNOPSIS
    Meldet einen bereits durch eine aktive Beziehung onboardeten Member ohne Fehlerzustand.

    .DESCRIPTION
    Diese reine Konsolenfunktion erläutert, dass mindestens eine aktive Governance-Beziehung die Initial-Phase
    abschließt. Fehlende oder veraltete weitere Templates werden nicht erneut als Onboarding behandelt, sondern an
    Vergleichs- oder Update-Operationen verwiesen. Sie liest und verändert keine Tenant-Ressource.

    .PARAMETER Member
    Der Member-FQDN.

    .PARAMETER ActiveRelationshipCount
    Anzahl der durch governedTenantId passenden aktiven Beziehungen.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die deutsche No-change-Meldung über Write-Log.

    .NOTES
    AlreadyOnboarded ist ein erfolgreicher No-change-Zustand; AuthenticationIdentity bleibt leer, wenn die fokussierte
    Operation den Member nicht anmelden musste.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [int] $ActiveRelationshipCount
    )

    Write-Log -Symbol Done -Message "$Member ist bereits onboardet."
    Write-Log -Indent 1 -Message "Aktive Governance-Beziehungen: $ActiveRelationshipCount"
    Write-Log -Indent 1 -Message (
        'Für die Prüfung und Aktualisierung bestehender Beziehungen verwenden Sie ' +
        '„Compare-GovernanceRelationship“ oder „Update-GovernanceRelationship“.'
    )
}

function Get-GovernanceOnboardingCompletionSummary {
    <#
    .SYNOPSIS
    Aggregiert Onboarding-Ergebnisse zu den exakt für Option [1] vorgesehenen Abschlusszählern.

    .DESCRIPTION
    Diese reine Darstellungs-Hilfsfunktion zählt nur onboarding-spezifische Statuswerte. Bereits onboardete Member sind
    erfolgreich, aber nicht ausgewählt; Pending ist kein technischer Fehler. Wartungsfelder wie Current, Stale, Orphan
    oder Terminated werden weder gelesen noch angezeigt.

    .PARAMETER Result
    Onboarding-Ergebnisobjekte aus Invoke-GovernanceTenantOnboarding.ps1.

    .OUTPUTS
    PSCustomObject-Elemente mit Label und Count für Show-GovernanceOperationCompletion.

    .NOTES
    Ausgewählte Member entspricht den Ergebnissen, die nicht nur den No-change-Status AlreadyOnboarded tragen.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })
    $selectedCount = @(
        $items | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'Status' -Default '') -ne 'AlreadyOnboarded'
        }
    ).Count

    return @(
        [pscustomobject]@{ Label = 'Ausgewählte Member'; Count = $selectedCount }
        [pscustomobject]@{ Label = 'Neu onboardet'; Count = @($items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq 'Onboarded' }).Count }
        [pscustomobject]@{ Label = 'Bereits onboardet'; Count = @($items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq 'AlreadyOnboarded' }).Count }
        [pscustomobject]@{ Label = 'Onboarding ausstehend'; Count = @($items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq 'PendingOnboarding' }).Count }
        [pscustomobject]@{ Label = 'Übersprungen'; Count = @($items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq 'Skipped' }).Count }
        [pscustomobject]@{ Label = 'Fehlgeschlagen'; Count = @($items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq 'Failed' }).Count }
    )
}

function Write-GovernanceOnboardingResultSummary {
    <#
    .SYNOPSIS
    Zeigt Onboarding-Ergebnisse als nummerierte, deutsch beschriftete Statusgruppen an.

    .DESCRIPTION
    Diese reine Konsolenfunktion verwendet ausschließlich das onboarding-spezifische Ergebnisobjekt. Interne Statuswerte
    bleiben unverändert, werden aber in getrennten, nummerierten Fachabschnitten dargestellt. Jede Abschnittsnummer
    beginnt bei 1. Die Reihenfolge innerhalb einer Gruppe folgt der bekannten Konfigurationsreihenfolge; ohne diese
    Reihenfolge wird nach MemberTenantFqdn sortiert. AlreadyOnboarded verwendet wegen großer Umgebungen kompakte
    Einzeiler und eine gemeinsame No-action-Aussage. Ausgeführte, ausstehende, übersprungene oder fehlgeschlagene
    Onboardings erhalten detaillierte Blöcke. Die Funktion benötigt keine zusätzlichen Graph-Abfragen und verändert weder
    Rückgabeobjekte noch Tenant-Zustand.

    .PARAMETER Result
    Strukturierte Ergebnisse aus Invoke-GovernanceTenantOnboarding.ps1.

    .PARAMETER MemberOrder
    Optionale konfigurierte Member-FQDNs in ihrer bereits bestätigten Reihenfolge. Fehlt sie, werden Ergebnisse nach
    MemberTenantFqdn sortiert.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die aggregierte sowie nach Status gruppierte Zusammenfassung über Write-Log.

    .NOTES
    Das Toolkit verwendet Get-GovernanceOnboardingCompletionSummary zusätzlich für den Abschlussblock. Diese Funktion
    ändert weder die strukturierten Ergebnisse noch die Completion-Zähler.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @(),

        [AllowEmptyCollection()]
        [string[]] $MemberOrder = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })
    $orderIndex = @{}
    $orderPosition = 0

    # Nur bereits vorhandene Konfigurationsreihenfolge anwenden; bei fehlender Vorgabe bleibt die Anzeige deterministisch nach FQDN.
    foreach ($configuredMember in @($MemberOrder)) {
        $normalizedMember = ([string] $configuredMember).Trim()

        if (
            -not [string]::IsNullOrWhiteSpace($normalizedMember) -and
            -not $orderIndex.ContainsKey($normalizedMember)
        ) {
            $orderIndex[$normalizedMember] = $orderPosition
            $orderPosition++
        }
    }

    $fallbackOrder = [int]::MaxValue
    $orderedItems = if ($orderIndex.Count -gt 0) {
        @(
            $items | Sort-Object -Property @(
                @{
                    Expression = {
                        $fqdn = [string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantFqdn')

                        if ($orderIndex.ContainsKey($fqdn)) {
                            [int] $orderIndex[$fqdn]
                        }
                        else {
                            $fallbackOrder
                        }
                    }
                }
                @{
                    Expression = {
                        [string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantFqdn')
                    }
                }
            )
        )
    }
    else {
        @(
            $items | Sort-Object -Property @{
                Expression = {
                    [string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantFqdn')
                }
            }
        )
    }

    $summary = @(Get-GovernanceOnboardingCompletionSummary -Result $items)
    Write-Log -Message ''
    Write-Log -Message 'ONBOARDING-ERGEBNIS'
    Write-Log -Message '-------------------'
    Write-Log -Message 'Ergebnis der in diesem Lauf ausgewählten Onboarding-Vorgänge'
    Write-Log -Message ''

    foreach ($entry in $summary) {
        Write-Log -Message ("$($entry.Label): $($entry.Count)")
    }

    Write-Log -Message ''

    # Anzeigename nur verwenden, wenn er zuverlässig vom FQDN abweicht; andernfalls bleibt die kompakte FQDN-Zeile.
    $getMemberIdentity = {
        param(
            [Parameter(Mandatory)]
            [object] $Item
        )

        $memberName = ([string] (Get-SafeProperty -InputObject $Item -Name 'MemberName')).Trim()
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $Item -Name 'MemberTenantFqdn')).Trim()

        if (
            -not [string]::IsNullOrWhiteSpace($memberName) -and
            -not [string]::Equals(
                $memberName,
                $memberFqdn,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        ) {
            return "$memberName | $memberFqdn"
        }

        return $memberFqdn
    }

    # Jeder Status erhält eine eigene Abschnittsnummerierung. Leere Abschnitte werden vollständig ausgelassen.
    $sectionDefinitions = @(
        [pscustomobject]@{ Status = 'AlreadyOnboarded'; Title = 'BEREITS ONBOARDETE MEMBER'; Underline = '-------------------------' }
        [pscustomobject]@{ Status = 'Onboarded'; Title = 'NEU ONBOARDETE MEMBER'; Underline = '---------------------' }
        [pscustomobject]@{ Status = 'PendingOnboarding'; Title = 'AUSSTEHENDE ONBOARDINGS'; Underline = '-----------------------' }
        [pscustomobject]@{ Status = 'Skipped'; Title = 'ÜBERSPRUNGENE MEMBER'; Underline = '--------------------' }
        [pscustomobject]@{ Status = 'Failed'; Title = 'FEHLGESCHLAGENE MEMBER'; Underline = '----------------------' }
    )

    foreach ($section in $sectionDefinitions) {
        $sectionItems = @(
            $orderedItems | Where-Object {
                [string] (Get-SafeProperty -InputObject $_ -Name 'Status' -Default '') -eq [string] $section.Status
            }
        )

        if ($sectionItems.Count -eq 0) {
            continue
        }

        Write-Log -Message $section.Title
        Write-Log -Message $section.Underline
        Write-Log -Message ''

        # Kompakte No-change-Liste ohne Leerzeilen zwischen den Einträgen skaliert für viele bereits onboardete Member.
        if ($section.Status -eq 'AlreadyOnboarded') {
            for ($index = 0; $index -lt $sectionItems.Count; $index++) {
                $item = $sectionItems[$index]
                $identity = & $getMemberIdentity -Item $item
                $activeRelationshipCount = [int] (
                    Get-SafeProperty -InputObject $item -Name 'RelationshipsVerified' -Default 0
                )
                Write-Log -Message "[$($index + 1)] $identity | Aktive Beziehungen: $activeRelationshipCount"
            }

            Write-Log -Message ''
            Write-Log -Message 'Für diese Member ist keine Onboarding-Aktion erforderlich.'
            Write-Log -Message ''
            continue
        }

        # Ausgeführte und nicht abgeschlossene Vorgänge detailliert darstellen; Nummerierung je Abschnitt neu beginnen.
        for ($index = 0; $index -lt $sectionItems.Count; $index++) {
            $item = $sectionItems[$index]
            $identity = & $getMemberIdentity -Item $item
            $expected = [int] (Get-SafeProperty -InputObject $item -Name 'RelationshipsExpected' -Default 0)
            $verified = [int] (Get-SafeProperty -InputObject $item -Name 'RelationshipsVerified' -Default 0)
            $requestsFound = [int] (Get-SafeProperty -InputObject $item -Name 'InitialRequestsFound' -Default 0)
            $requestsCreated = [int] (Get-SafeProperty -InputObject $item -Name 'InitialRequestsCreated' -Default 0)
            $requestsAccepted = [int] (Get-SafeProperty -InputObject $item -Name 'RequestsAccepted' -Default 0)
            $reason = ([string] (Get-SafeProperty -InputObject $item -Name 'Reason' -Default '')).Trim()
            $remainingKnownRequests = [Math]::Max(0, $requestsFound + $requestsCreated - $requestsAccepted)
            $remainingRelationships = [Math]::Max(0, $expected - $verified)
            $remainingRequests = [Math]::Max($remainingKnownRequests, $remainingRelationships)
            Write-Log -Message "[$($index + 1)] $identity"

            switch ($section.Status) {
                'Onboarded' {
                    Write-Log -Message "    Erwartete Beziehungen:     $expected"
                    Write-Log -Message "    Verifizierte Beziehungen: $verified"
                    Write-Log -Message "    Requests gefunden:         $requestsFound"
                    Write-Log -Message "    Requests erstellt:         $requestsCreated"
                    Write-Log -Message "    Requests angenommen:       $requestsAccepted"
                }
                'PendingOnboarding' {
                    $pendingReason = if ([string]::IsNullOrWhiteSpace($reason)) { 'Nicht angegeben' } else { $reason }
                    Write-Log -Message "    Erwartete Beziehungen:     $expected"
                    Write-Log -Message "    Verifizierte Beziehungen:  $verified"
                    Write-Log -Message "    Weiterhin ausstehend:      $remainingRequests"
                    Write-Log -Message "    Grund:                     $pendingReason"
                }
                'Skipped' {
                    Write-Log -Message '    Keine Änderung durchgeführt.'
                }
                'Failed' {
                    $failure = Protect-SensitiveText -Value (
                        [string] (Get-SafeProperty -InputObject $item -Name 'Error' -Default 'Unbekannter Fehler.')
                    )
                    Write-Log -Message "    Fehler: $failure"
                }
            }

            if ($index -lt $sectionItems.Count - 1) {
                Write-Log -Message ''
            }
        }

        Write-Log -Message ''
    }
}

function Get-GovernanceToolkitMenuOperation {
    <#
    .SYNOPSIS
    Liefert die deklarative Zielstruktur des sichtbaren Governance-Toolkits mit Verfügbarkeit und Handler-Metadaten.

    .DESCRIPTION
    Diese rein lokale Definitionsfunktion beschreibt ausschließlich die sichtbaren Menüoperationen [1] bis [7].
    Verfügbare Einträge besitzen den Namen des fokussierten Skripts; geplante Einträge bleiben ohne Handler, bis ihr
    finaler Funktionsumfang auditiert, implementiert und validiert wurde. Sie ruft weder AzureApiEngine noch Microsoft
    Graph auf und ist unabhängig von den weiterhin unterstützten historischen direkten -Action-Werten.

    .PARAMETER Number
    Optionale sichtbare Menünummer von 1 bis 7. Ohne Angabe werden alle Einträge in ihrer Zielreihenfolge ausgegeben.

    .OUTPUTS
    PSCustomObject mit Number, Section, Name, Description, TargetDescription, Availability, ScriptName und Handler.

    .NOTES
    Ein späterer Aktivierungsschritt ändert einen vorhandenen Eintrag auf Availability = Available und ergänzt ScriptName,
    ohne die sichtbare Nummerierung oder Abschnittsstruktur neu aufzubauen.
    #>
    param(
        [ValidateSet('', '1', '2', '3', '4', '5', '6', '7')]
        [string] $Number = ''
    )

    $operations = @(
        [pscustomobject]@{
            Number            = '1'
            Section           = 'ONBOARDING'
            Name              = 'Invoke-GovernanceTenantOnboarding'
            Description       = @('Noch nicht verwaltete Member-Tenants über den 3-Wege-Handshake onboarden')
            TargetDescription = 'Noch nicht verwaltete Member-Tenants über den 3-Wege-Handshake onboarden'
            Availability      = 'Available'
            ScriptName        = 'Invoke-GovernanceTenantOnboarding.ps1'
            Handler           = 'Invoke-GovernanceToolkitSelection'
        }
        [pscustomobject]@{
            Number            = '2'
            Section           = 'ERMITTLUNG'
            Name              = 'Get-GovernanceTemplate'
            Description       = @('Verwaltete Governance Policy Templates und Zuweisungen anzeigen')
            TargetDescription = 'Verwaltete Governance Policy Templates und Zuweisungen anzeigen'
            Availability      = 'Available'
            ScriptName        = 'Get-GovernanceTemplate.ps1'
            Handler           = 'Invoke-GovernanceToolkitSelection'
        }
        [pscustomobject]@{
            Number            = '3'
            Section           = 'ERMITTLUNG'
            Name              = 'Get-GovernanceRelationship'
            Description       = @(
                'Governance-Beziehungen für alle oder einen bestimmten Member anzeigen'
                'Filter: aktiv, beendet oder alle'
            )
            TargetDescription = 'Governance-Beziehungen für alle oder einen bestimmten Member anzeigen; Filter: aktiv, beendet oder alle'
            Availability      = 'Available'
            ScriptName        = 'Get-GovernanceRelationship.ps1'
            Handler           = 'Invoke-GovernanceRelationshipInventoryMenuOperation'
        }
        [pscustomobject]@{
            Number            = '4'
            Section           = 'BEZIEHUNGSPFLEGE'
            Name              = 'Compare-GovernanceRelationship'
            Description       = @('Bestehende Beziehungen mit den aktuellen Templates vergleichen')
            TargetDescription = 'Bestehende Beziehungen mit den aktuellen Templates vergleichen'
            Availability      = 'Available'
            ScriptName        = 'Compare-GovernanceRelationship.ps1'
            Handler           = 'Invoke-GovernanceComparisonMenuOperation'
        }
        [pscustomobject]@{
            Number            = '5'
            Section           = 'BEZIEHUNGSPFLEGE'
            Name              = 'Update-GovernanceRelationship'
            Description       = @('Fehlende oder veraltete Beziehungen aktualisieren')
            TargetDescription = 'Fehlende oder veraltete Beziehungen aktualisieren'
            Availability      = 'Available'
            ScriptName        = 'Update-GovernanceRelationship.ps1'
            Handler           = 'Invoke-GovernanceUpdateMenuOperation'
        }
        [pscustomobject]@{
            Number            = '6'
            Section           = 'BEREINIGUNG'
            Name              = 'Remove-GovernanceRelationshipCandidate'
            Description       = @('Verwaiste oder leere Beziehungen nach Bestätigung beenden')
            TargetDescription = 'Verwaiste oder leere Beziehungen nach Bestätigung beenden'
            Availability      = 'Available'
            ScriptName        = 'Remove-GovernanceRelationshipCandidate.ps1'
            Handler           = 'Invoke-GovernanceCleanupMenuOperation'
        }
        [pscustomobject]@{
            Number            = '7'
            Section           = 'BEREINIGUNG'
            Name              = 'Remove-GovernanceRelationship'
            Description       = @('Eine oder alle aktiven Beziehungen eines Members nach Bestätigung beenden')
            TargetDescription = 'Eine oder alle aktiven Beziehungen eines Members nach Bestätigung beenden'
            Availability      = 'Planned'
            ScriptName        = ''
            Handler           = ''
        }
    )

    if (-not [string]::IsNullOrWhiteSpace($Number)) {
        return @($operations | Where-Object { [string] $_.Number -eq $Number })[0]
    }

    return $operations
}

function Show-GovernanceToolkitMenu {
    <#
    .SYNOPSIS
    Zeigt das sichtbare Zielmenü des Governance Relationship Toolkits mit aktiven und geplanten Operationen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion rendert die deklarativen Zieloperationen [1] bis [7] aus
    Get-GovernanceToolkitMenuOperation. [1] bis [6] sind verfügbar; [7] wird mit "In Vorbereitung"
    markiert. Historische direkte -Action-Werte bleiben bewusst unsichtbar. Die Funktion hat keinen Bezug zu Master001
    oder einem Member-Tenant, ruft weder AzureApiEngine noch Microsoft Graph auf und trifft keine Routingentscheidung.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die Menüzeilen ausschließlich über Write-Log.

    .NOTES
    AzureApiEngine erscheint bewusst nicht als Menüeintrag; das Menü bildet ausschließlich fachliche Operationen ab.
    #>
    param()

    $menuLines = [System.Collections.Generic.List[object]]::new()
    $currentSection = ''

    foreach ($operation in @(Get-GovernanceToolkitMenuOperation)) {
        if ([string] $operation.Section -ne $currentSection) {
            $currentSection = [string] $operation.Section
            $menuLines.Add([pscustomobject]@{ Text = ''; Color = '' })
            $menuLines.Add([pscustomobject]@{ Text = " $currentSection"; Color = 'Cyan' })
            $menuLines.Add([pscustomobject]@{ Text = ' ' + ('-' * $currentSection.Length); Color = 'DarkGray' })
            $menuLines.Add([pscustomobject]@{ Text = ''; Color = '' })
        }

        $menuLines.Add([pscustomobject]@{
                Text  = " [$($operation.Number)] $($operation.Name)"
                Color = ''
            })

        foreach ($descriptionLine in @($operation.Description)) {
            $menuLines.Add([pscustomobject]@{
                    Text  = "     $descriptionLine"
                    Color = 'DarkGray'
                })
        }

        if ([string] $operation.Availability -eq 'Planned') {
            $menuLines.Add([pscustomobject]@{
                    Text  = '     Status: In Vorbereitung'
                    Color = 'DarkYellow'
                })
        }

        $menuLines.Add([pscustomobject]@{ Text = ''; Color = '' })
    }

    $menuLines.Add([pscustomobject]@{ Text = ' -----------------------------------------------------------------------'; Color = 'DarkGray' })
    $menuLines.Add([pscustomobject]@{ Text = ''; Color = '' })
    $menuLines.Add([pscustomobject]@{ Text = ' [Q] Toolkit beenden'; Color = '' })

    foreach ($entry in $menuLines) {
        $segment = New-ConsoleSegment -Text $entry.Text -Color $entry.Color
        Write-Log -Message $entry.Text -ConsoleLine @($segment)
    }
}

function Show-GovernancePlannedOperation {
    <#
    .SYNOPSIS
    Zeigt für eine geplante sichtbare Menüoperation den einheitlichen, wirkungslosen Informationsdialog.

    .DESCRIPTION
    Diese reine Präsentationsfunktion wird nur für Menüeinträge mit Availability = Planned aufgerufen. Sie nennt Name
    und Ziel der geplanten Operation, bestätigt ausdrücklich, dass keine Änderung in Microsoft Entra erfolgt, und
    wartet ausschließlich auf H oder h. Ungültige und leere Eingaben werden wiederholt. Sie ruft kein fokussiertes
    Skript, keine AzureApiEngine-Funktion und keinen Microsoft-Graph-Endpunkt auf und gibt keine Fachobjekte zurück.

    .PARAMETER Operation
    Der deklarative Menüeintrag aus Get-GovernanceToolkitMenuOperation.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    Kein Rückgabewert. Kehrt nach H/h zum Aufrufer zurück.

    .NOTES
    Der Aufrufer zeigt danach den standardisierten HAUPTMENÜ-Trenner; diese Funktion erzeugt keinen Completion-Block.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Operation,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $menuLines = @(
        ''
        'FUNKTION IN VORBEREITUNG'
        '------------------------'
        ''
        'Die ausgewählte Funktion ist im Zielmenü bereits vorgesehen, wurde aber noch'
        'nicht auf ihren endgültigen, eigenständigen Funktionsumfang umgestellt.'
        ''
        "Funktion: $([string] $Operation.Name)"
        "Ziel:     $([string] $Operation.TargetDescription)"
        ''
        'Es wurden keine Änderungen in Microsoft Entra vorgenommen.'
        ''
        '[H] Zurück zum Hauptmenü'
        ''
    )

    foreach ($line in $menuLines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-Log -Symbol Wait -Message 'Auswahl eingeben:'
        $rawAnswer = $ui.ReadLine()
        $answer = if ($null -eq $rawAnswer) { '' } else { ([string] $rawAnswer).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return
        }

        Write-Log -Level WARN -Message 'Bitte [H] eingeben, um zum Hauptmenü zurückzukehren.'
    }
}

function Read-GovernanceToolkitPimDurationHours {
    <#
    .SYNOPSIS
    Liest die PIM-Aktivierungsdauer ausschließlich bei tatsächlich erforderlicher Aktivierung ein.

    .DESCRIPTION
    Diese Funktion gehört zur gemeinsamen interaktiven Konsoleneingabe und wird nicht in Start-GovernanceToolkit.ps1
    oder Pim.ps1 definiert. Console.ps1 wird vor Initialize-GovernanceToolkitContext und Initialize-GovernanceRole
    geladen; der Launcher bindet anschließend das konkrete CommandInfo explizit an den PIM-DurationProvider. Dadurch
    trennt der Callback die Konsolenabfrage vollständig von der fachlichen PIM-Rollenauswahl und bleibt von der
    dynamischen Funktionssicht innerhalb von Pim.ps1 unabhängig.
    Direkte nicht interaktive Skriptaufrufe erreichen diese Funktion nicht, sofern kein Toolkit-Provider übergeben wird.
    Fehlt die Dauer trotzdem in einer nicht interaktiven Nutzung, wird vor Read-Host ein eindeutiger Parameterfehler
    ausgelöst. In einer interaktiven Nutzung wählt eine leere Eingabe 2 Stunden; ganze Werte von 1 bis 8 werden
    akzeptiert und ungültige Werte mit erneuter Abfrage abgelehnt. Die Funktion liest oder verändert keinen Tenant-
    Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER RequestedHours
    Optionaler kompatibler Wert von -RoleActivationDurationHours. Wird er explizit geliefert, erfolgt keine Abfrage und
    der Wert wird ohne Verwendung von Read-Host validiert.

    .PARAMETER WasSupplied
    Kennzeichnet einen explizit gelieferten Kompatibilitätswert.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    System.Int32. Eine ganze Stundenzahl zwischen 1 und 8.

    .NOTES
    Diese Präsentationsfunktion liefert ausschließlich Stunden. Der Launcher-Callback speichert sie einmalig und gibt
    Minuten an das unveränderte Initialize-GovernanceRole-Callback-Vertragsobjekt weiter.
    #>
    param(
        [string] $RequestedHours = '',

        [switch] $WasSupplied,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($WasSupplied) {
        $suppliedText = $RequestedHours.Trim()

        if ($suppliedText -notmatch '^[1-8]$') {
            throw "Ungültige PIM-Aktivierungsdauer '$suppliedText'; zulässig sind ganze Stunden von 1 bis 8."
        }

        return [int] $suppliedText
    }

    # Nicht-interaktive Aufrufe dürfen niemals Read-Host oder eine Test-UI verwenden, wenn die Pflichtdauer fehlt.
    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        throw (
            'Die PIM-Aktivierungsdauer fehlt. In einer nicht interaktiven Sitzung muss ' +
            '-RoleActivationDurationHours mit einem ganzzahligen Wert von 1 bis 8 angegeben werden.'
        )
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        # Leere Eingabe entspricht 2 Stunden; ungültige Werte werden ohne Fachlogik oder Tenantzugriff wiederholt.
        $prompt = 'Dauer der PIM-Rollenaktivierung in Stunden [Standard: 2, Maximum: 8]:'
        Write-Log -Message $prompt -ConsoleLine @(New-ConsoleSegment -Text $prompt)
        $rawValue = $ui.ReadLine()
        $textValue = if ($null -eq $rawValue) { '' } else { ([string] $rawValue).Trim() }

        if ([string]::IsNullOrWhiteSpace($textValue)) {
            return 2
        }

        if ($textValue -match '^[1-8]$') {
            return [int] $textValue
        }

        Write-Log -Level WARN -Message "Ungültige Eingabe '$textValue'. Zulässig sind ganze Stunden von 1 bis 8."
    }
}

function Read-GovernanceOperatorInput {
    <#
    .SYNOPSIS
    Fragt fehlende Befehlsparameter oder Menüeingaben interaktiv vom Operator ab und unterstützt nicht-interaktive Läufe.

    .DESCRIPTION
    Diese Konsolen-Eingabefunktion wird von Start-GovernanceToolkit.ps1 sowie von allen fokussierten Operator-Skripten
    aufgerufen, wenn ein benötigter Wert nicht bereits auf der Kommandozeile übergeben wurde. Wurde bereits ein
    nicht-leerer Wert übergeben (-CurrentValue), gibt sie diesen sofort ohne Rückfrage zurück. Ist der Wert leer und die
    Sitzung nicht interaktiv, bricht sie bei Pflichtwerten mit einer klaren deutschen Fehlermeldung zum fehlenden
    Parameter ab. Sie arbeitet rein lokal ohne Microsoft-Graph-Aufruf und verändert keinen Tenant-Zustand.

    .PARAMETER Prompt
    Der dem Operator anzuzeigende Eingabehinweis.

    .PARAMETER ParameterName
    Name des zugehörigen Skriptparameters für präzise Fehlermeldungen in nicht interaktiven Sitzungen.

    .PARAMETER CurrentValue
    Bereits über die Kommandozeile übergebener Wert; ist er gefüllt, entfällt jede interaktive Abfrage.

    .PARAMETER DefaultValue
    Optionaler Vorschlagswert, der bei leerer Eingabe (Eingabetaste) übernommen wird.

    .PARAMETER AllowEmpty
    Erlaubt eine leere Eingabe, wenn der Parameter fachlich optional ist.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests (Standard: $Host.UI).

    .OUTPUTS
    System.String. Der übergebene, eingegebene oder aus dem Standardwert übernommene Text (getrimmt).

    .NOTES
    Liest wie Read-TerminationAnswer über ReadLine() der Host-Benutzeroberfläche und protokolliert Eingabeaufforderungen über Write-Log.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Prompt,

        [Parameter(Mandatory)]
        [string] $ParameterName,

        [AllowNull()]
        [AllowEmptyString()]
        [string] $CurrentValue = '',

        [AllowNull()]
        [AllowEmptyString()]
        [string] $DefaultValue = '',

        [switch] $AllowEmpty,

        [AllowNull()]
        [object] $HostUi = $null
    )

    # Bereits per Parameter übergebene Werte niemals erneut interaktiv abfragen.
    if (-not [string]::IsNullOrWhiteSpace($CurrentValue)) {
        return $CurrentValue.Trim()
    }

    # In nicht interaktiven Sitzungen ohne Test-UI entweder leeren Optionalwert liefern oder Pflichtparameter anmahnen.
    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        if (-not [string]::IsNullOrWhiteSpace($DefaultValue)) {
            return $DefaultValue.Trim()
        }

        if ($AllowEmpty) {
            return ''
        }

        throw "Für den nicht interaktiven Aufruf fehlt der erforderliche Parameter -$ParameterName."
    }

    # Eingabeaufforderung anzeigen und Zeile von der Konsole lesen.
    $promptSuffix = if (-not [string]::IsNullOrWhiteSpace($DefaultValue)) { " [Standard: $DefaultValue]" } else { '' }
    Write-Log -Symbol Wait -Message "${Prompt}${promptSuffix}:"

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    $rawInput = $ui.ReadLine()
    $trimmed = if ($null -eq $rawInput) { '' } else { ([string] $rawInput).Trim() }

    if ([string]::IsNullOrWhiteSpace($trimmed) -and -not [string]::IsNullOrWhiteSpace($DefaultValue)) {
        return $DefaultValue.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($trimmed) -and -not $AllowEmpty) {
        throw "Keine Eingabe für -$ParameterName erhalten; der Vorgang wurde abgebrochen."
    }

    return $trimmed
}

function Read-GovernanceToolkitMenuSelection {
    <#
    .SYNOPSIS
    Liest eine gültige Hauptmenüauswahl wiederholt ein, ohne leere oder ungültige Operatorangaben als Abbruch zu behandeln.

    .DESCRIPTION
    Diese Konsolenfunktion wird ausschließlich für die interaktive Hauptmenüschleife von Start-GovernanceToolkit.ps1
    verwendet. Sie erlaubt die sichtbaren Optionen 1 bis 7 und Q, zeigt bei leerer oder ungültiger Eingabe eine deutsche
    Meldung und fragt nur den Auswahlprompt erneut. Dadurch bleibt die bereits authentifizierte Master-Sitzung bestehen.
    In einem nicht interaktiven Aufruf ohne -Action bleibt dagegen der frühere Pflichtparameterfehler erhalten.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. Eine getrimmte gültige Auswahl von 1 bis 7 oder Q.

    .NOTES
    Direkte nicht interaktive Parameterprüfungen erfolgen weiterhin außerhalb dieser interaktiven Hilfsfunktion.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        throw 'Für den nicht interaktiven Aufruf fehlt der erforderliche Parameter -Action.'
    }

    while ($true) {
        $inputParameters = @{
            Prompt        = 'Auswahl eingeben (1-7 oder Q)'
            ParameterName = 'Action'
            AllowEmpty    = $true
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @inputParameters
        $normalized = ([string] $selection).Trim().ToUpperInvariant()

        if ($normalized -eq 'Q' -or $normalized -in @('1', '2', '3', '4', '5', '6', '7')) {
            return $normalized
        }

        # Leere und ungültige interaktive Eingaben sind korrigierbar; nur ein direkter Pflichtparameterfehler bricht ab.
        Write-Log -Level WARN -Message 'Bitte eine gültige Menüoption eingeben.'
    }
}

function Read-GovernanceRelationshipFilter {
    <#
    .SYNOPSIS
    Zeigt den Beziehungsfilter an und liest eine gültige Auswahl 1 bis 3 oder H.

    .DESCRIPTION
    Diese Konsolenfunktion wird nach Umfang und Member-Auswahl der sichtbaren Operation [3] sowie in den historischen
    direkten Beziehungsansichten verwendet. Leere Eingabe
    bedeutet Active, weil aktive Governance Relationships die skalierbare Standardansicht sind. Die Auswahl wird auf
    Active, Terminated und All abgebildet. Ausstehend beziehungsweise pending gehört zu Governance Relationship Requests
    und wird in dieser Beziehungsansicht bewusst nicht als Statusfilter angeboten. H liefert $null, sodass der Launcher
    ohne Graph-Aufruf zum Hauptmenü zurückkehrt. Ungültige Eingaben werden als korrigierbare Operatorfehler wiederholt.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String oder $null. Active, Terminated, All oder $null für H.

    .NOTES
    Die Funktion führt ausschließlich Konsoleneingaben aus; Beziehungsliste und Graph-Aufrufe bleiben in der Fachoperation.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $menuLines = @(
        ''
        'BEZIEHUNGSFILTER'
        '----------------'
        ''
        '[1] Nur aktive Beziehungen'
        '[2] Nur beendete Beziehungen'
        '[3] Alle Beziehungen'
        '[H] Zurück zum Hauptmenü'
        ''
    )

    foreach ($line in $menuLines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $filterParameters = @{
            Prompt        = 'Filter auswählen'
            ParameterName = 'RelationshipStatus'
            DefaultValue  = '1'
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @filterParameters
        $normalized = ([string] $selection).Trim().ToUpperInvariant()

        switch ($normalized) {
            '1' { return 'Active' }
            '2' { return 'Terminated' }
            '3' { return 'All' }
            'H' { return $null }
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Filter auswählen.'
    }
}

function Read-GovernanceRelationshipScope {
    <#
    .SYNOPSIS
    Liest den sichtbaren Beziehungsumfang Alle konfigurierten Member, genau ein Member oder Zurück.

    .DESCRIPTION
    Diese rein interaktive Präsentationsfunktion gehört zur finalen sichtbaren Menüoperation [3]. Sie liest ausschließlich
    eine lokale Auswahl, wobei leere Eingabe Alle konfigurierten Member bedeutet. Geplante Businesslogik, Member-Anmeldung
    und Microsoft Graph werden nicht aufgerufen. H liefert $null und lässt den Menüablauf ohne Fachoperation zum Hauptmenü
    zurückkehren.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. AllConfiguredMembers, OneMember oder $null für H.

    .NOTES
    Ungültige oder leere Auswahlen außer dem dokumentierten Leerstandard werden korrigierbar wiederholt.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $menuLines = @(
        ''
        'BEZIEHUNGSUMFANG'
        '----------------'
        ''
        '[1] Alle konfigurierten Member'
        '[2] Einen bestimmten Member auswählen'
        '[H] Zurück zum Hauptmenü'
        ''
    )

    foreach ($line in $menuLines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $scopeParameters = @{
            Prompt        = 'Auswahl eingeben'
            ParameterName = 'RelationshipScope'
            DefaultValue  = '1'
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @scopeParameters
        $normalized = ([string] $selection).Trim().ToUpperInvariant()

        switch ($normalized) {
            '1' { return 'AllConfiguredMembers' }
            '2' { return 'OneMember' }
            'H' { return $null }
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Beziehungsumfang auswählen.'
    }
}

function Read-GovernanceConfiguredMemberSelection {
    <#
    .SYNOPSIS
    Wählt genau einen Member aus einer bereits lokal validierten konfigurierten Member-Metadatenliste.

    .DESCRIPTION
    Diese Präsentationsfunktion zeigt ausschließlich die nummerierte, konfigurierte Member-Liste in ihrer übergebenen
    Reihenfolge. Beliebige FQDN-Eingaben sind technisch nicht möglich. Sie gibt genau das ausgewählte Metadatenobjekt
    zurück oder $null bei H und ruft weder AzureApiEngine noch Microsoft Graph auf.

    .PARAMETER ConfiguredMember
    Geordnete Member-Metadaten aus Get-GovernanceConfiguredMemberMetadata.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .PARAMETER Heading
    Überschrift, unter der die bereits eingeschränkte Member-Liste angezeigt wird.

    .PARAMETER EmptyMessage
    Meldung, die bei einer leeren übergebenen Member-Liste angezeigt wird.

    .OUTPUTS
    PSCustomObject des ausgewählten konfigurierten Members oder $null für H.

    .NOTES
    Die Auswahl ändert keine Konfiguration und authentifiziert erst nach vollständiger Scope- und Filterauswahl keinen
    Member; der anschließende Handler arbeitet ausschließlich im bestehenden Master-Kontext.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember,

        [AllowNull()]
        [object] $HostUi = $null,

        [ValidateNotNullOrEmpty()]
        [string] $Heading = 'MEMBER AUSWÄHLEN',

        [ValidateNotNullOrEmpty()]
        [string] $EmptyMessage = 'Die Konfiguration enthält keine auswählbaren Member.'
    )

    $members = @($ConfiguredMember | Where-Object { $null -ne $_ })
    Write-Log -Message ''
    Write-Log -Message $Heading
    Write-Log -Message ('-' * $Heading.Length)
    Write-Log -Message ''

    for ($index = 0; $index -lt $members.Count; $index++) {
        $member = $members[$index]
        $memberName = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
        $memberFqdn = [string] (
            Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $member -Name 'TenantPrimaryDomain'
            )
        )
        $memberText = if (
            -not [string]::IsNullOrWhiteSpace($memberName) -and
            -not [string]::Equals($memberName, $memberFqdn, [System.StringComparison]::OrdinalIgnoreCase)
        ) {
            "$memberName | $memberFqdn"
        }
        else {
            $memberFqdn
        }
        $line = "[$($index + 1)] $memberText"
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    if ($members.Count -eq 0) {
        Write-Log -Level WARN -Message $EmptyMessage
    }

    Write-Log -Message '[H] Zurück' -ConsoleLine @(New-ConsoleSegment -Text '[H] Zurück')

    while ($true) {
        Write-Log -Symbol Wait -Message 'Member auswählen:'
        $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
        $answer = if ($null -eq ($raw = $ui.ReadLine())) { '' } else { ([string] $raw).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }

        $position = 0

        if (
            [int]::TryParse($answer, [ref] $position) -and
            $position -ge 1 -and
            $position -le $members.Count
        ) {
            return $members[$position - 1]
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen konfigurierten Member auswählen.'
    }
}

function Read-GovernanceComparisonScope {
    <#
    .SYNOPSIS
    Liest den finalen Vergleichsumfang Alle konfigurierten Member, genau einen onboardeten Member oder Zurück.

    .DESCRIPTION
    Diese reine Präsentationsfunktion gehört ausschließlich zur sichtbaren Menüoperation [4]. Sie validiert eine lokale
    Auswahl; leere Eingabe bedeutet alle konfigurierten Member. Ungültige Eingaben werden korrigierbar
    wiederholt. Sie ruft keinen fokussierten Skriptaufruf, keine Engine und keinen Graph-Endpunkt auf.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    System.String. AllMaintenanceMembers, OneMaintenanceMember oder $null für H.

    .NOTES
    Die tatsächliche Onboarding-Eligibility wird nach dieser Scope-Auswahl im zentralen Assessment bestimmt.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $menuLines = @(
        ''
        'VERGLEICHSUMFANG'
        '----------------'
        ''
        '[1] Alle konfigurierten Member bewerten'
        '[2] Einen bestimmten onboardeten Member auswählen'
        '[H] Zurück zum Hauptmenü'
        ''
    )

    foreach ($line in $menuLines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $scopeParameters = @{
            Prompt        = 'Auswahl eingeben'
            ParameterName = 'ComparisonScope'
            DefaultValue  = '1'
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @scopeParameters
        $normalized = ([string] $selection).Trim().ToUpperInvariant()

        switch ($normalized) {
            '1' { return 'AllMaintenanceMembers' }
            '2' { return 'OneMaintenanceMember' }
            'H' { return $null }
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Vergleichsumfang auswählen.'
    }
}

function Read-GovernanceUpdateScope {
    <#
    .SYNOPSIS
    Liest den finalen Umfang von sichtbarer Option [5]: alle betroffenen oder genau einen onboardeten Member.

    .DESCRIPTION
    Diese reine Menüfunktion fragt ausschließlich Auswahl, keine Member-Daten, und ruft weder Graph noch Engine auf.
    Die konkrete Maintenance-Eligibility wird anschließend im frischen Option-[4]-Assessment geprüft. Leere Eingabe
    bedeutet alle onboardeten Member mit Handlungsbedarf. Ungültige Eingaben werden lokal wiederholt.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. AllMaintenanceMembers, OneMaintenanceMember oder $null für H.

    .NOTES
    Die Auswahl aktiviert noch keine Member-Sitzung und sendet keine Mutation.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $lines = @(
        ''
        'AKTUALISIERUNGSUMFANG'
        '---------------------'
        ''
        '[1] Alle onboardeten Member mit Handlungsbedarf'
        '[2] Einen bestimmten onboardeten Member auswählen'
        '[H] Zurück zum Hauptmenü'
        ''
    )

    foreach ($line in $lines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $inputParameters = @{
            Prompt        = 'Auswahl eingeben'
            ParameterName = 'UpdateScope'
            DefaultValue  = '1'
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @inputParameters

        switch (([string] $selection).Trim().ToUpperInvariant()) {
            '1' { return 'AllMaintenanceMembers' }
            '2' { return 'OneMaintenanceMember' }
            'H' { return $null }
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Aktualisierungsumfang auswählen.'
    }
}

function Show-GovernanceMainMenuSeparator {
    <#
    .SYNOPSIS
    Trennt eine abgeschlossene Operatorausgabe visuell vom anschließend erneut angezeigten Hauptmenü.

    .DESCRIPTION
    Diese reine Präsentationsfunktion wird ausschließlich im interaktiven Toolkit gezeigt, nachdem der Operator aus
    einem Abschlussblock oder einem vorgelagerten Untermenü mit H zurückkehrt. Sie wiederholt weder den
    authentifizierten Sitzungsheader noch irgendeine Graph- oder Geschäftsinformation, verändert keinen Zustand und
    ruft Microsoft Graph nicht auf.

    .OUTPUTS
    Kein Rückgabewert. Schreibt den Hauptmenü-Trenner über Write-Log.

    .NOTES
    Beim initialen Anzeigen des Hauptmenüs wird die Funktion nicht aufgerufen.
    #>
    param()

    $line = '=' * 73

    foreach ($entry in @($line, ' HAUPTMENÜ', $line)) {
        $color = if ($entry -eq ' HAUPTMENÜ') { 'Cyan' } else { 'DarkGray' }
        Write-Log -Message $entry -ConsoleLine @(New-ConsoleSegment -Text $entry -Color $color)
    }
}

function Show-GovernanceOperationCompletion {
    <#
    .SYNOPSIS
    Hält eine abgeschlossene interaktive Menüoperation sichtbar, bis der Operator mit H zum Hauptmenü zurückkehrt.

    .DESCRIPTION
    Diese Präsentationsfunktion wird nur aus der erfolgreichen interaktiven Schleife von Start-GovernanceToolkit.ps1
    aufgerufen. Der Launcher liefert Vorgangsnamen, Ergebnisanzahl und Ergebnisbezeichnung ausdrücklich; die Funktion
    untersucht keine Fachobjekte und rät keinen Typ. Dadurch bleibt die formatierte Ausgabe sichtbar und der direkte
    Aufruf fokussierter Skripte wartet niemals auf Benutzereingaben. Leere oder ungültige Antworten werden wiederholt;
    Q wird in diesem Abschlussblock bewusst nicht angeboten.

    .PARAMETER OperationName
    Deutsche Bezeichnung der tatsächlich abgeschlossenen Menüoperation.

    .PARAMETER ResultCount
    Optionale bereits vom Launcher berechnete Anzahl der fachlichen Ausgabeobjekte.

    .PARAMETER ResultLabel
    Deutsche Bezeichnung der Anzahl, etwa Angezeigte Templates oder Verarbeitete Member.

    .PARAMETER Summary
    Optionale ausdrücklich vom Launcher bereitgestellte Zeilen aus Label und Count oder Value. Vorhandene Einträge
    ersetzen die einfache ResultCount-Zeile und ermöglichen unterschiedliche fachliche Zähler beziehungsweise Texte.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    Kein Rückgabewert. Kehrt erst nach Eingabe h oder H zurück und zeigt anschließend den Hauptmenü-Trenner.

    .NOTES
    Führt weder Authentifizierung noch Graph-Aufrufe aus und verändert keine Ergebnis- oder Sitzungsobjekte. Label und
    Wert werden zentral in genau dieser Funktion mit mindestens einem sichtbaren Leerzeichen nach dem Doppelpunkt
    formatiert; längere Labels können die Ausrichtung erweitern, werden aber nie ohne Abstand an den Wert angehängt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $OperationName,

        [AllowNull()]
        [object] $ResultCount = $null,

        [string] $ResultLabel = 'Angezeigte Ergebnisse',

        [AllowEmptyCollection()]
        [object[]] $Summary = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    $line = '+' + ('-' * 71) + '+'
    $title = '| ' + 'AUSGABE ABGESCHLOSSEN'.PadRight(69) + '|'
    Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line -Color 'DarkGray')
    Write-Log -Message $title -ConsoleLine @(New-ConsoleSegment -Text $title -Color 'Cyan')
    Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line -Color 'DarkGray')
    Write-Log -Message ''
    $writeCompletionPair = {
        param(
            [string] $Label,
            [AllowNull()]
            [object] $Value
        )

        $labelWithColon = "${Label}:"
        $labelWidth = [Math]::Max(28, $labelWithColon.Length + 1)
        Write-Log -Message (" $($labelWithColon.PadRight($labelWidth))$Value")
    }
    & $writeCompletionPair -Label 'Vorgang' -Value $OperationName

    $summaryItems = @($Summary | Where-Object { $null -ne $_ })

    if ($summaryItems.Count -gt 0) {
        foreach ($summaryItem in $summaryItems) {
            $summaryLabel = [string] (Get-SafeProperty -InputObject $summaryItem -Name 'Label' -Default '')
            $summaryValue = Get-SafeProperty -InputObject $summaryItem -Name 'Value'

            if ($null -eq $summaryValue) {
                $summaryValue = [int] (Get-SafeProperty -InputObject $summaryItem -Name 'Count' -Default 0)
            }

            & $writeCompletionPair -Label $summaryLabel -Value $summaryValue
        }
    }
    elseif ($PSBoundParameters.ContainsKey('ResultCount') -and $null -ne $ResultCount) {
        & $writeCompletionPair -Label $ResultLabel -Value ([int] $ResultCount)
    }

    Write-Log -Message ''
    Write-Log -Message '[H] Zurück zum Hauptmenü' -ConsoleLine @(
        New-ConsoleSegment -Text '[H] Zurück zum Hauptmenü'
    )
    Write-Log -Message ''
    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    # Nur eine ausdrückliche H-Eingabe beendet die Pause; leere und ungültige Antworten bleiben korrigierbar.
    while ($true) {
        Write-Log -Symbol Wait -Message 'Auswahl eingeben:'
        $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            Show-GovernanceMainMenuSeparator
            return
        }

        Write-Log -Level WARN -Message 'Bitte [H] eingeben, um zum Hauptmenü zurückzukehren.'
    }
}

function Write-GovernanceToolkitHeader {
    <#
    .SYNOPSIS
    Zeigt den bestätigten Master001-Kontext des Toolkits mit Konto, Rolle(n), Zuweisungszeiten und Member-Anzahl an.

    .DESCRIPTION
    Diese reine Darstellungsfunktion wird von Start-GovernanceToolkit.ps1 genau nach erfolgreicher Master-Anmeldung und
    Rollenvorbereitung und vor dem ersten Anzeigen des Hauptmenüs aufgerufen. Sie liest ausschließlich den bereits
    authentifizierten Master001-Kontext im Arbeitsspeicher, ruft keine Microsoft-Graph-Ressource auf und verändert
    weder Tenant-Zustand noch Sitzungsobjekte. Rolle und Aktivierungszeit erscheinen bewusst als getrennte Felder;
    eine dauerhaft aktive Zuweisung wird als "Zuweisung: Dauerhaft aktiv" dargestellt. Sind mehrere relevante Rollen
    aktiv, wird jede Rolle mit eigener Zeitangabe ausgegeben.

    .PARAMETER SessionContext
    Der persistente Kontext aus der Toolkit-Startphase mit MasterSession und konfigurierter Member-Liste.

    .PARAMETER PowerShellVersion
    Optionaler Versionswert für die Darstellung (Standard: $PSVersionTable.PSVersion). Nur für Offline-Tests
    überschreibbar.

    .OUTPUTS
    Kein Rückgabewert. Schreibt alle Kopfzeilen über Write-Log.

    .NOTES
    Die vorhandenen UTC-Zeitpunkte werden ausschließlich für die Anzeige in Ortszeit und 24-Stunden-Format konvertiert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $SessionContext,

        [string] $PowerShellVersion = ([string] $PSVersionTable.PSVersion)
    )

    $masterSession = $SessionContext.MasterSession
    $memberCount = @($SessionContext.ConfiguredMembers).Count
    $line = '+' + ('-' * 71) + '+'

    # Titelframe und Master-/Kontokontext aus dem erfolgreichen Startup-Kontext ausgeben.
    Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    $titleText = '| ' + 'TOOLKIT FÜR GOVERNANCE-BEZIEHUNGEN'.PadRight(69) + '|'
    Write-Log -Message $titleText -ConsoleLine @(New-ConsoleSegment -Text $titleText)
    Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    Write-Log -Message " PowerShell $PowerShellVersion $($script:ConsoleDot) Verbunden: $($masterSession.Account)" -ConsoleLine @(
        New-ConsoleSegment -Text "PowerShell $PowerShellVersion $($script:ConsoleDot) Verbunden: $($masterSession.Account)"
    )
    Write-Log -Message " Master-Tenant: $($SessionContext.GoverningTenantFqdn)" -ConsoleLine @(
        New-ConsoleSegment -Text "Master-Tenant: $($SessionContext.GoverningTenantFqdn)"
    )

    # Alle aus Master001 ermittelten relevanten Rollen gruppieren und jede mit eigener Zuweisungsart anzeigen.
    $roleAssignments = @(Get-SafeArray -InputObject $masterSession -Name 'RoleAssignments')

    if ($roleAssignments.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace([string] $masterSession.RoleName)) {
        $roleAssignments = @(
            [pscustomobject]@{
                RoleName         = [string] $masterSession.RoleName
                RoleDefinitionId = [string] $masterSession.RoleDefinitionId
                AssignmentType   = [string] $masterSession.RoleAssignmentType
                StartUtc         = $masterSession.RoleStartUtc
                EndUtc           = $masterSession.RoleEndUtc
            }
        )
    }

    $roleGroups = @(
        $roleAssignments |
            Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string] $_.RoleName) } |
            Group-Object -Property RoleName
    )

    if ($roleGroups.Count -eq 0) {
        Write-Log -Message ' Aktive Rolle: unbekannt' -ConsoleLine @(New-ConsoleSegment -Text 'Aktive Rolle: unbekannt')
    }
    else {
        foreach ($roleGroup in $roleGroups) {
            $entries = @($roleGroup.Group)
            $permanentEntry = $entries |
                Where-Object { $null -eq $_.EndUtc } |
                Sort-Object -Property StartUtc -Descending |
                Select-Object -First 1
            $latestEntry = $entries |
                Where-Object { $null -ne $_.EndUtc } |
                Sort-Object -Property EndUtc -Descending |
                Select-Object -First 1
            $selectedEntry = if ($null -ne $permanentEntry) { $permanentEntry } else { $latestEntry }

            Write-Log -Message " Aktive Rolle: $($roleGroup.Name)" -ConsoleLine @(
                New-ConsoleSegment -Text "Aktive Rolle: $($roleGroup.Name)"
            )

            if ($null -ne $selectedEntry -and $null -eq $selectedEntry.EndUtc) {
                Write-Log -Message ' Zuweisung: Dauerhaft aktiv' -ConsoleLine @(
                    New-ConsoleSegment -Text 'Zuweisung: Dauerhaft aktiv'
                )
            }
            elseif ($null -ne $selectedEntry -and $null -ne $selectedEntry.StartUtc -and $null -ne $selectedEntry.EndUtc) {
                $startLocal = ([DateTime] $selectedEntry.StartUtc).ToLocalTime()
                $endLocal = ([DateTime] $selectedEntry.EndUtc).ToLocalTime()
                $periodText = '{0:HH:mm}–{1:HH:mm} Uhr' -f $startLocal, $endLocal
                Write-Log -Message " Aktivierungszeit: $periodText" -ConsoleLine @(
                    New-ConsoleSegment -Text "Aktivierungszeit: $periodText"
                )
            }
            else {
                Write-Log -Message ' Zuweisung: Aktiv; Zeitwerte nicht verfügbar' -ConsoleLine @(
                    New-ConsoleSegment -Text 'Zuweisung: Aktiv; Zeitwerte nicht verfügbar'
                )
            }
        }
    }

    Write-Log -Message " Konfigurierte Member: $memberCount" -ConsoleLine @(
        New-ConsoleSegment -Text "Konfigurierte Member: $memberCount"
    )
    Write-Log -Message ''
}

function Write-GovernanceDiagnosticDetails {
    <#
    .SYNOPSIS
    Zeigt die tatsächlich verfügbaren, tokenbereinigten Diagnoseinformationen eines originalen Fehlers interaktiv an.

    .DESCRIPTION
    Diese Darstellungsfunktion wird nur auf Auswahl [D] in Invoke-GovernanceErrorDecision geöffnet. Sie arbeitet mit dem
    von New-GovernanceDiagnosticRecord erzeugten Objekt für einen Master001- oder Member-Fehler, zeigt Vorgang,
    Geschäftsschritt, Tenant, Zeitpunkt, Ausnahmetyp, HTTP-/Graph-Daten, Ziel-Request, Templatekontext, sichere
    Tokenmetadaten, Fehlerstelle, ScriptStackTrace, Korrelations-ID, Request-ID und die vollständige Exception
    einschließlich InnerException an. Roh-Token und Authorization-Header werden nie angezeigt. Alle Texte werden
    unmittelbar vor der Ausgabe über Protect-SensitiveText bereinigt. Das originale ErrorRecord bleibt unverändert. Die
    Funktion ruft keine Microsoft-Graph-Ressource auf und verändert keinen Tenant-Zustand.

    .PARAMETER DiagnosticRecord
    Das unveränderte Diagnosekontextobjekt aus New-GovernanceDiagnosticRecord.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests. Standard ist $Host.UI.

    .OUTPUTS
    Kein Rückgabewert. Kehrt erst nach Eingabe [B] zur Fehlerauswahl zurück.

    .NOTES
    Fehlende Korrelations-, Client-Request- oder Request-IDs werden mit "Nicht verfügbar" gekennzeichnet, niemals erfunden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $DiagnosticRecord,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $notAvailable = 'Nicht verfügbar'
    $tenantText = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.Tenant)) { $notAvailable } else { [string] $DiagnosticRecord.Tenant }
    $positionText = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.ErrorPosition)) { $notAvailable } else { [string] $DiagnosticRecord.ErrorPosition }
    $stackText = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.ScriptStackTrace)) { $notAvailable } else { [string] $DiagnosticRecord.ScriptStackTrace }
    $correlationText = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.CorrelationId)) { $notAvailable } else { [string] $DiagnosticRecord.CorrelationId }
    $clientRequestId = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'ClientRequestId')
    $clientRequestText = if ([string]::IsNullOrWhiteSpace($clientRequestId)) { $notAvailable } else { $clientRequestId }
    $requestText = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.RequestId)) { $notAvailable } else { [string] $DiagnosticRecord.RequestId }
    $timeText = ([DateTime] $DiagnosticRecord.Timestamp).ToString('dd.MM.yyyy HH:mm:ss')
    $httpStatus = Get-SafeProperty -InputObject $DiagnosticRecord -Name 'HttpStatusCode'
    $httpText = if ($null -eq $httpStatus -or [int] $httpStatus -eq 0) { $notAvailable } else { [string] $httpStatus }
    $graphCode = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'GraphErrorCode')
    $graphMessage = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'GraphMessage')
    $v1HttpStatus = Get-SafeProperty -InputObject $DiagnosticRecord -Name 'V1HttpStatusCode'
    $v1HttpText = if ($null -eq $v1HttpStatus -or [int] $v1HttpStatus -eq 0) {
        $notAvailable
    }
    else {
        [string] $v1HttpStatus
    }
    $v1GraphCode = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'V1GraphErrorCode')
    $v1GraphMessage = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'V1GraphMessage')
    $v1RequestText = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'V1RequestId')
    $v1ClientRequestText = [string] (
        Get-SafeProperty -InputObject $DiagnosticRecord -Name 'V1ClientRequestId'
    )
    $governanceRequestId = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'GovernanceRequestId')
    $memberTenantId = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'MemberTenantId')
    $templateId = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'TemplateId')
    $templateVersion = [string] (Get-SafeProperty -InputObject $DiagnosticRecord -Name 'TemplateVersion')
    $tokenMetadata = Get-SafeProperty -InputObject $DiagnosticRecord -Name 'TokenMetadata'
    $tokenText = if ($null -ne $tokenMetadata) {
        $issuedAt = Get-SafeProperty -InputObject $tokenMetadata -Name 'IssuedAt'
        $expires = Get-SafeProperty -InputObject $tokenMetadata -Name 'Expires'
        $issuedText = if ($null -eq $issuedAt) { $notAvailable } else { ([DateTime] $issuedAt).ToString('o') }
        $expiresText = if ($null -eq $expires) { $notAvailable } else { ([DateTime] $expires).ToString('o') }
        $activationStart = Get-SafeProperty -InputObject $tokenMetadata -Name 'PimActivationStartUtc'
        $activationEnd = Get-SafeProperty -InputObject $tokenMetadata -Name 'PimActivationEndUtc'
        $activationStartText = if ($null -eq $activationStart) { $notAvailable } else { ([DateTime] $activationStart).ToString('o') }
        $activationEndText = if ($null -eq $activationEnd) { $notAvailable } else { ([DateTime] $activationEnd).ToString('o') }
        (
            "session=$($tokenMetadata.SessionName); tid=$($tokenMetadata.TenantId); " +
            "homeTid=$($tokenMetadata.HomeTenantId); " +
            "oid=$($tokenMetadata.ObjectId); account=$($tokenMetadata.Account); " +
            "preferredUsername=$($tokenMetadata.PreferredUsername); azp/appid=$($tokenMetadata.ClientAppId); " +
            "iat=$issuedText; exp=$expiresText; " +
            "wids=$(@(Get-SafeArray -InputObject $tokenMetadata -Name 'Wids') -join ', '); " +
            "scp=$(@(Get-SafeArray -InputObject $tokenMetadata -Name 'Scopes') -join ', '); " +
            "hint=$($tokenMetadata.AuthenticationHintSupplied); " +
            "hintReason=$($tokenMetadata.AuthenticationHintReason); " +
            "selectAccount=$($tokenMetadata.ForceAccountSelection); " +
            "context=$($tokenMetadata.AuthenticationContextState); " +
            "role=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'RoleName'); " +
            "roleTemplateId=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'RoleTemplateId'); " +
            "pimActivationId=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'PimActivationId'); " +
            "pimStatus=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'PimActivationStatus'); " +
            "pimStart=$activationStartText; pimEnd=$activationEndText; " +
            "refreshAttempt=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'RefreshAttempt'); " +
            "maxAttempts=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'MaximumRefreshAttempts'); " +
            "expectedWids=$(Get-SafeProperty -InputObject $tokenMetadata -Name 'ExpectedRoleWidsPresent')"
        )
    }
    else {
        $notAvailable
    }

    # Detailansicht kontrolliert über Write-Log ausgeben; jedes Feld und die vollständige Exception vorab bereinigen.
    $detailLines = @(
        ''
        'DIAGNOSEDETAILS'
        '---------------'
        "Vorgang:           $($DiagnosticRecord.Operation)"
        "Geschäftsschritt:  $($DiagnosticRecord.BusinessStep)"
        "Tenant:            $tenantText"
        "Zeitpunkt:         $timeText"
        "Ausnahmetyp:       $($DiagnosticRecord.ErrorType)"
        "Fehlermeldung:     $($DiagnosticRecord.ConciseMessage)"
        "HTTP-Status:       $httpText"
        "Graph-Fehlercode:  $(if ([string]::IsNullOrWhiteSpace($graphCode)) { $notAvailable } else { $graphCode })"
        "Graph-Meldung:     $(if ([string]::IsNullOrWhiteSpace($graphMessage)) { $notAvailable } else { $graphMessage })"
        "v1.0 HTTP-Status:  $v1HttpText"
        "v1.0 Fehlercode:   $(if ([string]::IsNullOrWhiteSpace($v1GraphCode)) { $notAvailable } else { $v1GraphCode })"
        "v1.0 Meldung:      $(if ([string]::IsNullOrWhiteSpace($v1GraphMessage)) { $notAvailable } else { $v1GraphMessage })"
        "v1.0 Client-ID:    $(if ([string]::IsNullOrWhiteSpace($v1ClientRequestText)) { $notAvailable } else { $v1ClientRequestText })"
        "v1.0 Request-ID:   $(if ([string]::IsNullOrWhiteSpace($v1RequestText)) { $notAvailable } else { $v1RequestText })"
        "Governance-Request: $(if ([string]::IsNullOrWhiteSpace($governanceRequestId)) { $notAvailable } else { $governanceRequestId })"
        "Member-Tenant-ID:  $(if ([string]::IsNullOrWhiteSpace($memberTenantId)) { $notAvailable } else { $memberTenantId })"
        "Template:          $(if ([string]::IsNullOrWhiteSpace($templateId)) { $notAvailable } else { $templateId }) / Version $(if ([string]::IsNullOrWhiteSpace($templateVersion)) { $notAvailable } else { $templateVersion })"
        "Token-Metadaten:   $tokenText"
        "Fehlerstelle:      $positionText"
        "ScriptStackTrace:  $stackText"
        "Korrelations-ID:   $correlationText"
        "Client-Request-ID: $clientRequestText"
        "Request-ID:        $requestText"
        ''
        'Technische Ausnahme:'
        [string] $DiagnosticRecord.ExceptionText
        ''
        'Drücken Sie [B], um zur Fehlerauswahl zurückzukehren.'
    )

    foreach ($line in $detailLines) {
        $safeLine = Protect-SensitiveText -Value $line
        Write-Log -Message $safeLine -ConsoleLine @(New-ConsoleSegment -Text $safeLine)
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        $answer = $ui.ReadLine()

        if (([string] $answer).Trim().Equals('B', [System.StringComparison]::OrdinalIgnoreCase)) {
            return
        }

        Write-Log -Symbol Wait -Message 'Drücken Sie [B], um zur Fehlerauswahl zurückzukehren.'
    }
}

function Invoke-GovernanceErrorDecision {
    <#
    .SYNOPSIS
    Zeigt nach einem Fehler die kurze Meldung und die interaktive Auswahl D/R/H bzw. D/R/Q an.

    .DESCRIPTION
    Diese Konsolen-Steuerungsfunktion wird nach Fehlern in Master001 oder Member-Sitzungen nur aus dem interaktiven
    Toolkit aufgerufen. Sie wahrt den originalen ErrorRecord in DiagnosticRecord, zeigt zunächst ausschließlich eine
    kurze, bereinigte Meldung, bietet Diagnose, Wiederholung und den kontextgerechten Abbruchweg an und öffnet bei [D]
    Write-GovernanceDiagnosticDetails. Nach [B] kehrt sie zur identischen Fehlerauswahl zurück. Bei einem Startfehler
    vor Verfügbarkeit des Menüs gilt [Q] als Toolkit-Ende; nach Menüstart gilt [H] als Rückkehr zum Hauptmenü. Sie führt
    selbst keinen Graph-Aufruf aus.

    .PARAMETER DiagnosticRecord
    Das Diagnoseobjekt aus New-GovernanceDiagnosticRecord mit dem originalen ErrorRecord.

    .PARAMETER InitialMasterAuthentication
    Kennzeichnet einen Fehler vor Anzeige des Hauptmenüs; ersetzt [H] durch [Q] und [R] durch die Anmeldung-Wiederholung.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für Offline-Pester-Tests.

    .OUTPUTS
    System.String. Retry, ReturnToMenu oder ExitToolkit. In einer nicht interaktiven Sitzung wird der originale
    ErrorRecord per Write-Error ausgegeben und als Exception weitergereicht.

    .NOTES
    Die genaue Exception wird nie durch eine generische Ersatzexception überschrieben.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $DiagnosticRecord,

        [switch] $InitialMasterAuthentication,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $tenantSuffix = if ([string]::IsNullOrWhiteSpace([string] $DiagnosticRecord.Tenant)) {
        ''
    }
    else {
        " im Tenant '$($DiagnosticRecord.Tenant)'"
    }
    $failureGlyph = [string] [char] 0x2716
    $shortMessage = "$failureGlyph $($DiagnosticRecord.Operation)$tenantSuffix ist fehlgeschlagen: $($DiagnosticRecord.ConciseMessage)"
    Write-Log -Level ERROR -Message $shortMessage -ConsoleLine @(New-ConsoleSegment -Text $shortMessage -Color 'Red')

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        Write-Error -ErrorRecord $DiagnosticRecord.ErrorRecord
        throw $DiagnosticRecord.ErrorRecord
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        $options = if ($InitialMasterAuthentication) {
            @(
                '[D] Diagnosedetails anzeigen'
                '[R] Anmeldung erneut versuchen'
                '[Q] Toolkit beenden'
            )
        }
        else {
            @(
                '[D] Diagnosedetails anzeigen'
                '[R] Vorgang erneut versuchen'
                '[H] Zurück zum Hauptmenü'
            )
        }

        foreach ($option in $options) {
            Write-Log -Message $option -ConsoleLine @(New-ConsoleSegment -Text $option)
        }

        Write-Log -Symbol Wait -Message 'Auswahl eingeben:'
        $choice = ([string] $ui.ReadLine()).Trim().ToUpperInvariant()

        if ($choice -eq 'D') {
            Write-GovernanceDiagnosticDetails -DiagnosticRecord $DiagnosticRecord -HostUi $ui
            continue
        }

        if ($choice -eq 'R') {
            return 'Retry'
        }

        if (-not $InitialMasterAuthentication -and $choice -eq 'H') {
            return 'ReturnToMenu'
        }

        if ($InitialMasterAuthentication -and $choice -eq 'Q') {
            return 'ExitToolkit'
        }

        $valid = if ($InitialMasterAuthentication) { 'D, R oder Q' } else { 'D, R oder H' }
        Write-Log -Level WARN -Message "Ungültige Auswahl. Bitte $valid eingeben."
    }
}

function Get-GovernanceTemplateAssignmentValue {
    <#
    .SYNOPSIS
    Liest den ersten verfügbaren Alias einer Eigenschaft aus einer Graph-Template-Zuweisung.

    .DESCRIPTION
    Diese rein lesende Formatierungshilfe wird für Rollen- und Anwendungszuweisungen verwendet, weil Microsoft Graph
    je Ressourcenversion unterschiedliche, jedoch semantisch gleiche Feldnamen wie id, assignmentId oder
    applicationId liefern kann. Sie arbeitet ausschließlich auf dem bereits geladenen Zuweisungsobjekt, ruft keinen
    weiteren Graph-Endpunkt auf und verändert keine Daten. Leere Werte werden übersprungen; boolesche false-Werte
    bleiben als verfügbare Werte erhalten.

    .PARAMETER InputObject
    Das Rollen-, Anwendungs-, Ressourcen- oder Berechtigungsobjekt aus der Governance-Policy-Template-Antwort.

    .PARAMETER Name
    Priorisierte Liste möglicher Graph-Eigenschaftsnamen.

    .OUTPUTS
    System.Object oder $null. Der erste tatsächlich verfügbare Eigenschaftswert.

    .NOTES
    Verwendet Get-SafeProperty, damit fehlende optionale Felder unter StrictMode niemals als Fehler auftreten.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string[]] $Name
    )

    foreach ($candidate in $Name) {
        $value = Get-SafeProperty -InputObject $InputObject -Name $candidate

        if ($null -eq $value) {
            continue
        }

        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) {
            continue
        }

        return $value
    }

    return $null
}

function Format-GovernanceTemplateAssignmentValue {
    <#
    .SYNOPSIS
    Formatiert optionale Graph-Zuweisungswerte für die deutsche Template-Detailansicht.

    .DESCRIPTION
    Diese reine Darstellungsfunktion wandelt boolesche Werte, Sammlungen und komplexe optionale Werte in lesbaren Text
    um. Sie wird ausschließlich für bereits vorhandene Template-Zuweisungsdaten aufgerufen, nimmt keinen Graph-Aufruf
    vor und verändert weder das Ausgangsobjekt noch den Fachzustand.

    .PARAMETER Value
    Beliebiger optionaler Wert aus einer Rollen-, Anwendungs-, Scope- oder Berechtigungseigenschaft.

    .OUTPUTS
    System.String. Bereinigter Darstellungstext oder eine leere Zeichenfolge für $null.

    .NOTES
    Komplexe Werte werden kompakt als JSON dargestellt, damit vorhandene Scope- oder Berechtigungsinformationen nicht
    stillschweigend verloren gehen.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return ''
    }

    if ($Value -is [bool]) {
        if ($Value) {
            return 'Ja'
        }

        return 'Nein'
    }

    if ($Value -is [string] -or $Value -is [ValueType]) {
        return [string] $Value
    }

    if ($Value -is [System.Collections.IDictionary]) {
        return $Value | ConvertTo-Json -Depth 10 -Compress
    }

    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = @(
            foreach ($entry in $Value) {
                if ($null -eq $entry) {
                    continue
                }

                if ($entry -is [string] -or $entry -is [ValueType]) {
                    [string] $entry
                }
                else {
                    $entry | ConvertTo-Json -Depth 10 -Compress
                }
            }
        )

        return $parts -join '; '
    }

    return $Value | ConvertTo-Json -Depth 10 -Compress
}

function Write-GovernanceTemplateRoleAssignment {
    <#
    .SYNOPSIS
    Zeigt eine delegierte Rollenzuweisung eines Governance-Policy-Templates mit allen verfügbaren Details an.

    .DESCRIPTION
    Diese reine Darstellungsfunktion wird für jedes Element von
    delegatedAdministrationRoleAssignments in Write-GovernanceTemplateList aufgerufen. Microsoft Graph liefert je
    Zuweisung groupDisplayName, die Gruppenreferenz group und die tatsächlichen roleTemplates mit Rollenname und
    Rollendefinitions-ID. Optionale Zuweisungs-ID, Typ, Scope und Status werden nur angezeigt, wenn die vorhandene
    Antwort sie enthält. Kein Anzeigename wird über einen zusätzlichen Graph-Endpunkt nachgeladen.

    .PARAMETER Assignment
    Das unveränderte delegierte Rollenzuweisungsobjekt aus der Template-Antwort.

    .PARAMETER Position
    Einsbasierte Position der Zuweisung innerhalb des Templates.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich die strukturierten Zeilen über Write-Log.

    .NOTES
    Mehrere roleTemplates innerhalb derselben Gruppenzuweisung werden vollständig und nummeriert ausgegeben.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Assignment,

        [Parameter(Mandatory)]
        [int] $Position
    )

    $roles = [System.Collections.Generic.List[object]]::new()

    # Graph verbindet die fachliche Rollenzuweisung über group mit einer oder mehreren roleTemplates.
    foreach ($roleTemplate in @(Get-SafeArray -InputObject $Assignment -Name 'roleTemplates')) {
        $roleDisplay = [string] (
            Get-GovernanceTemplateAssignmentValue -InputObject $roleTemplate -Name @('name', 'displayName', 'roleDisplayName')
        )
        $roleDefinitionId = [string] (
            Get-GovernanceTemplateAssignmentValue -InputObject $roleTemplate -Name @('id', 'roleDefinitionId', 'templateId')
        )
        $roleTitle = if ($roleDisplay) { $roleDisplay } elseif ($roleDefinitionId) { $roleDefinitionId } else { 'Nicht verfügbar' }
        $roles.Add([pscustomobject]@{
                DisplayName     = $roleDisplay
                RoleDefinitionId = $roleDefinitionId
                Title           = $roleTitle
            })
    }

    $group = Get-SafeProperty -InputObject $Assignment -Name 'group'
    $groupName = [string] (
        Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('groupDisplayName', 'groupName')
    )

    if (-not $groupName) {
        $groupName = [string] (Get-GovernanceTemplateAssignmentValue -InputObject $group -Name @('displayName', 'name'))
    }

    $fallbackTitle = if ($groupName) { $groupName } else { 'Nicht verfügbar' }
    $heading = if ($roles.Count -gt 0) {
        @($roles | ForEach-Object { $_.Title }) -join ', '
    }
    else {
        $fallbackTitle
    }
    Write-Log -Indent 1 -Message "[$Position] $heading"

    if ($roles.Count -eq 1) {
        if ($roles[0].RoleDefinitionId) {
            Write-Log -Indent 2 -Message "Rollen-ID: $($roles[0].RoleDefinitionId)"
        }
    }
    else {
        for ($roleIndex = 0; $roleIndex -lt $roles.Count; $roleIndex++) {
            $roleEntry = $roles[$roleIndex]
            Write-Log -Indent 2 -Message "Rolle [$($roleIndex + 1)]: $($roleEntry.Title)"

            if ($roleEntry.RoleDefinitionId) {
                Write-Log -Indent 3 -Message "Rollen-ID: $($roleEntry.RoleDefinitionId)"
            }
        }
    }

    # Optional vorhandene Graph-Metadaten nur ausgeben, wenn die Antwort sie tatsächlich enthält.
    if ($groupName) {
        Write-Log -Indent 2 -Message "Gruppenname: $groupName"
    }

    $groupId = Get-GovernanceTemplateAssignmentValue -InputObject $group -Name @('id', 'objectId')

    if ($null -ne $groupId) {
        Write-Log -Indent 2 -Message "Gruppen-ID: $(Format-GovernanceTemplateAssignmentValue -Value $groupId)"
    }

    $optionalFields = @(
        [pscustomobject]@{
            Label = 'Zuweisungs-ID'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('assignmentId', 'id')
        }
        [pscustomobject]@{
            Label = 'Zuweisungstyp'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('assignmentType', 'type')
        }
        [pscustomobject]@{
            Label = 'Bereich'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('scope', 'directoryScopeId', 'scopes')
        }
        [pscustomobject]@{
            Label = 'Status'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('state', 'status', 'isEnabled', 'enabled', 'active', 'isActive')
        }
    )

    foreach ($field in $optionalFields) {
        if ($null -ne $field.Value) {
            Write-Log -Indent 2 -Message "$($field.Label): $(Format-GovernanceTemplateAssignmentValue -Value $field.Value)"
        }
    }
}

function Write-GovernanceTemplateApplicationAssignment {
    <#
    .SYNOPSIS
    Zeigt eine mehrinstanzenfähige Anwendungszuweisung eines Governance-Policy-Templates vollständig an.

    .DESCRIPTION
    Diese reine Darstellungsfunktion verarbeitet jedes Element aus multiTenantApplicationsToProvision. Anzeigename,
    appId und objectId sowie requiredResourceAccesses mit resourceAppId und permissions kommen direkt aus der bereits
    geladenen Microsoft-Graph-Antwort. Optionale IDs, Service-Principal-ID, Typ, Scope, Rollen und Status werden nur
    ausgegeben, wenn vorhanden. Zusätzliche Graph-Aufrufe zur Namensauflösung werden nicht ausgeführt.

    .PARAMETER Assignment
    Das unveränderte Anwendungszuweisungsobjekt aus der Template-Antwort.

    .PARAMETER Position
    Einsbasierte Position der Anwendungszuweisung innerhalb des Templates.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich die strukturierten Zeilen über Write-Log.

    .NOTES
    Delegierte und Anwendungsberechtigungen aus requiredResourceAccesses werden mit ID, Name und Typ dargestellt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Assignment,

        [Parameter(Mandatory)]
        [int] $Position
    )

    $displayName = [string] (
        Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('displayName', 'name', 'applicationDisplayName')
    )
    $appId = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('appId', 'applicationId', 'clientId')
    $objectId = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('servicePrincipalId', 'servicePrincipalObjectId', 'objectId')
    $title = if ($displayName) { $displayName } elseif ($null -ne $appId) { [string] $appId } else { 'Nicht verfügbar' }
    Write-Log -Indent 1 -Message "[$Position] $title"

    $directFields = @(
        [pscustomobject]@{
            Label = 'Anwendungs-ID (appId)'
            Value = $appId
        }
        [pscustomobject]@{
            Label = 'Service-Principal-Objekt-ID'
            Value = $objectId
        }
        [pscustomobject]@{
            Label = 'Zuweisungs-ID'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('assignmentId', 'id')
        }
        [pscustomobject]@{
            Label = 'Zuweisungstyp'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('assignmentType', 'type')
        }
        [pscustomobject]@{
            Label = 'Rolle'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('appRole', 'appRoleId', 'role', 'roleId')
        }
        [pscustomobject]@{
            Label = 'Bereich'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('scope', 'scopes', 'directoryScopeId')
        }
        [pscustomobject]@{
            Label = 'Status'
            Value = Get-GovernanceTemplateAssignmentValue -InputObject $Assignment -Name @('state', 'status', 'isEnabled', 'enabled', 'active', 'isActive')
        }
    )

    foreach ($field in $directFields) {
        if ($null -ne $field.Value) {
            Write-Log -Indent 2 -Message "$($field.Label): $(Format-GovernanceTemplateAssignmentValue -Value $field.Value)"
        }
    }

    # requiredResourceAccesses enthält die Graph-Anwendungsberechtigungen einschließlich Ressource, Name, ID und Typ.
    $requiredResources = @(
        Get-SafeArray -InputObject $Assignment -Name 'requiredResourceAccesses'
    )

    if ($requiredResources.Count -gt 0) {
        Write-Log -Indent 2 -Message 'Zugewiesene Berechtigungen:'

        for ($resourceIndex = 0; $resourceIndex -lt $requiredResources.Count; $resourceIndex++) {
            $resource = $requiredResources[$resourceIndex]
            $resourceAppId = Get-GovernanceTemplateAssignmentValue -InputObject $resource -Name @('resourceAppId', 'resourceId')

            if ($null -ne $resourceAppId) {
                Write-Log -Indent 3 -Message "Ressourcen-App-ID: $(Format-GovernanceTemplateAssignmentValue -Value $resourceAppId)"
            }

            foreach ($permission in @(Get-SafeArray -InputObject $resource -Name 'permissions')) {
                $permissionName = Get-GovernanceTemplateAssignmentValue -InputObject $permission -Name @('name', 'displayName', 'value')
                $permissionId = Get-GovernanceTemplateAssignmentValue -InputObject $permission -Name @('id', 'permissionId')
                $permissionType = Get-GovernanceTemplateAssignmentValue -InputObject $permission -Name @('type', 'kind')
                $permissionTitle = if ($null -ne $permissionName) {
                    [string] $permissionName
                }
                elseif ($null -ne $permissionId) {
                    [string] $permissionId
                }
                else {
                    'Nicht verfügbar'
                }
                $permissionParts = [System.Collections.Generic.List[string]]::new()

                if ($null -ne $permissionId) {
                    $permissionParts.Add("ID: $(Format-GovernanceTemplateAssignmentValue -Value $permissionId)")
                }

                if ($null -ne $permissionType) {
                    $permissionParts.Add("Typ: $(Format-GovernanceTemplateAssignmentValue -Value $permissionType)")
                }

                $permissionSuffix = if ($permissionParts.Count -gt 0) {
                    " ($($permissionParts -join ', '))"
                }
                else {
                    ''
                }
                Write-Log -Indent 3 -Message "Berechtigung: $permissionTitle$permissionSuffix"
            }
        }
    }

    # Manche Graph-/Deserialisierungsversionen stellen zusätzliche direkte Berechtigungen oder Rollen bereit.
    $directPermissions = @(
        Get-SafeArray -InputObject $Assignment -Name 'assignedPermissions'
        Get-SafeArray -InputObject $Assignment -Name 'permissions'
    )

    foreach ($permission in $directPermissions) {
        Write-Log -Indent 2 -Message "Berechtigung: $(Format-GovernanceTemplateAssignmentValue -Value $permission)"
    }
}

function Write-GovernanceTemplateList {
    <#
    .SYNOPSIS
    Gibt gelesene Governance-Policy-Templates aus Master001 übersichtlich auf der Konsole aus, ohne sie zu verändern.

    .DESCRIPTION
    Diese Darstellungsfunktion bereitet die Ergebnisse von Get-GovernanceTemplate.ps1 für den Operator auf der Konsole
        und in der Logdatei auf. Sie zeigt je Template Zusammenfassung, Description, sämtliche delegierte Rollen und
        sämtliche Anwendungszuweisungen einschließlich vorhandener Berechtigungen. Eine von Graph gelieferte leere
        Sammlung wird von einer nicht gelieferten oder ungültigen Sammlung getrennt dargestellt. Anzeigenamen stammen aus
        den bereits in der Graph-Antwort enthaltenen roleTemplates bzw. Anwendungsobjekten; es erfolgt kein zusätzlicher
        Graph-Aufruf. Die Funktion gibt kein verändertes Objekt zurück.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des abgefragten Master001-Tenants.

    .PARAMETER Template
    Die anzuzeigenden Template-Objekte aus Get-ManagedTemplate einschließlich ihrer beiden verschachtelten
    Graph-Zuweisungssammlungen.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die konsolenseitige Detailausgabe und die unveränderten Pipeline-Objekte bleiben getrennt. Direktes Aufrufen von
    Get-GovernanceTemplate.ps1 oder ein nicht interaktiver -Action-Aufruf geben die vollständigen strukturierten Objekte
    zurück; die interaktive Menüschleife unterdrückt deren erneute automatische Konsolenformatierung nach der Darstellung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [AllowEmptyCollection()]
        [object[]] $Template = @()
    )

    $items = @($Template | Where-Object { $null -ne $_ })
    $templateLabel = if ($items.Count -eq 1) {
        'verwaltetes Governance-Policy-Template'
    }
    else {
        'verwaltete Governance-Policy-Templates'
    }
    Write-Log -Symbol Info -Message "Master ${GoverningTenantFqdn}: $($items.Count) $templateLabel gelesen."

    foreach ($item in $items) {
        # Die Zuweisungssammlungen direkt am Template lesen; der Launcher und diese Darstellung verändern sie nicht.
        $roleAssignments = @(Get-SafeArray -InputObject $item -Name 'delegatedAdministrationRoleAssignments')
        $applicationAssignments = @(Get-SafeArray -InputObject $item -Name 'multiTenantApplicationsToProvision')
        $displayName = [string] (Get-SafeProperty -InputObject $item -Name 'DisplayName')
        $templateId = [string] (Get-SafeProperty -InputObject $item -Name 'Id')
        $description = [string] (Get-SafeProperty -InputObject $item -Name 'Description')
        $version = Get-SafeProperty -InputObject $item -Name 'Version'
        $tier = Get-SafeProperty -InputObject $item -Name 'Tier'
        $part = Get-SafeProperty -InputObject $item -Name 'Part'
        $roleAvailableValue = Get-SafeProperty -InputObject $item -Name 'RoleAssignmentsAvailable'
        $roleAvailable = if ($null -eq $roleAvailableValue) { $true } else { [bool] $roleAvailableValue }
        $roleState = [string] (Get-SafeProperty -InputObject $item -Name 'RoleAssignmentsState')
        $roleIssue = [string] (Get-SafeProperty -InputObject $item -Name 'RoleAssignmentsIssue')
        $applicationAvailableValue = Get-SafeProperty -InputObject $item -Name 'ApplicationAssignmentsAvailable'
        $applicationAvailable = if ($null -eq $applicationAvailableValue) { $true } else { [bool] $applicationAvailableValue }
        $applicationState = [string] (Get-SafeProperty -InputObject $item -Name 'ApplicationAssignmentsState')
        $applicationIssue = [string] (Get-SafeProperty -InputObject $item -Name 'ApplicationAssignmentsIssue')

        Write-Log -Message ''
        Write-Log -Message $displayName
        Write-Log -Message ('-' * [Math]::Max(1, $displayName.Length))
        Write-Log -Indent 1 -Message "Template-ID: $templateId"
        if (-not [string]::IsNullOrWhiteSpace($description)) {
            Write-Log -Indent 1 -Message "Beschreibung: $description"
        }
        Write-Log -Indent 1 -Message "Version: $(Get-VersionText -Value $version)"
        Write-Log -Indent 1 -Message "Tier: $tier"
        Write-Log -Indent 1 -Message "Teil: $part"

        if ($roleAvailable) {
            Write-Log -Indent 1 -Message "Rollenzuweisungen: $($roleAssignments.Count)"
        }
        else {
            Write-Log -Indent 1 -Message 'Rollenzuweisungen: nicht verfügbar'
        }

        if ($applicationAvailable) {
            Write-Log -Indent 1 -Message "Anwendungszuweisungen: $($applicationAssignments.Count)"
        }
        else {
            Write-Log -Indent 1 -Message 'Anwendungszuweisungen: nicht verfügbar'
        }

        Write-Log -Message ''

        if ($roleAvailable) {
            Write-Log -Message "Rollenzuweisungen ($($roleAssignments.Count)):"

            if ($roleAssignments.Count -eq 0) {
                Write-Log -Indent 1 -Message 'Keine Rollenzuweisungen vorhanden.'
            }
            else {
                for ($roleIndex = 0; $roleIndex -lt $roleAssignments.Count; $roleIndex++) {
                    Write-GovernanceTemplateRoleAssignment -Assignment $roleAssignments[$roleIndex] -Position ($roleIndex + 1)
                    Write-Log -Message ''
                }
            }
        }
        else {
            Write-Log -Message 'Rollenzuweisungen:'
            $roleUnavailableText = if ([string]::IsNullOrWhiteSpace($roleIssue)) {
                if ($roleState -eq 'Malformed') {
                    'Die Eigenschaft enthält ungültige Daten.'
                }
                else {
                    'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
                }
            }
            else {
                $roleIssue
            }
            Write-Log -Indent 1 -Message $roleUnavailableText
        }

        if ($applicationAvailable) {
            Write-Log -Message "Anwendungszuweisungen ($($applicationAssignments.Count)):"

            if ($applicationAssignments.Count -eq 0) {
                Write-Log -Indent 1 -Message 'Keine Anwendungszuweisungen vorhanden.'
            }
            else {
                for ($applicationIndex = 0; $applicationIndex -lt $applicationAssignments.Count; $applicationIndex++) {
                    Write-GovernanceTemplateApplicationAssignment -Assignment $applicationAssignments[$applicationIndex] -Position ($applicationIndex + 1)
                    Write-Log -Message ''
                }
            }
        }
        else {
            Write-Log -Message 'Anwendungszuweisungen:'
            $applicationUnavailableText = if ([string]::IsNullOrWhiteSpace($applicationIssue)) {
                if ($applicationState -eq 'Malformed') {
                    'Die Eigenschaft enthält ungültige Daten.'
                }
                else {
                    'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
                }
            }
            else {
                $applicationIssue
            }
            Write-Log -Indent 1 -Message $applicationUnavailableText
        }
    }
}

function Write-GovernanceRelationshipList {
    <#
    .SYNOPSIS
    Gibt gefilterte Governance-Beziehungen aus Master001 als skalierbare deutsche Übersicht und kompakte Detailansicht aus.

    .DESCRIPTION
    Diese Darstellungsfunktion zeigt für Get-GovernanceRelationship.ps1 eine kompakte Zusammenfassung des Member- und
    Statusfilters sowie jede bereits lokal gefilterte Beziehung mit Template, Status, Member, Tenant-ID, Policy-ID,
    Version und Erstellungszeit. Template-Namen werden aus den bereits geladenen Master001-Templates oder optionalen
    Snapshot-Feldern aufgelöst. Fehlt das Template einer beendeten historischen Beziehung, wird dies klar
    gekennzeichnet. Die Funktion ruft Microsoft Graph nicht auf und verändert weder Graph- noch Rückgabeobjekte.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des abgefragten Master001-Tenants.

    .PARAMETER GovernedTenantFqdn
    Optionaler Member-FQDN-Filter, falls nur ein bestimmter Member abgefragt wurde.

    .PARAMETER GovernedTenantId
    Bereits aufgelöste governedTenantId für die optionale Member-Ansicht.

    .PARAMETER RelationshipStatus
    Wirksamer Filter Active, Terminated oder All.

    .PARAMETER TemplateDisplayName
    Hashtable mit Template-ID als Schlüssel und Anzeigename als Wert aus einem bereits vollständig gelesenen
    Policy-Template-Verzeichnis.

    .PARAMETER Relationship
    Die aus Microsoft Graph gelesenen Beziehungsobjekte.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Reine Präsentationsfunktion ohne Einfluss auf Rückgabewerte oder Fachlogik. Es erfolgen keine Namensauflösungen über
    zusätzliche Beziehungs- oder Tenant-Endpunkte.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [string] $GovernedTenantFqdn = '',

        [string] $GovernedTenantId = '',

        [ValidateSet('Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = 'Active',

        [hashtable] $TemplateDisplayName = @{},

        [AllowEmptyCollection()]
        [object[]] $Relationship = @()
    )

    $items = @($Relationship | Where-Object { $null -ne $_ })
    $statusText = switch ($RelationshipStatus) {
        'Active' { 'Aktiv' }
        'Terminated' { 'Beendet' }
        'All' { 'Alle' }
    }
    $memberLabel = ''

    if ($GovernedTenantFqdn) {
        foreach ($item in $items) {
            $candidateName = [string] (Get-SafeProperty -InputObject $item -Name 'governedTenantName')

            if (-not [string]::IsNullOrWhiteSpace($candidateName)) {
                $memberLabel = $candidateName
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($memberLabel)) {
            $memberLabel = $GovernedTenantFqdn
        }
    }

    # Vor der Detailausgabe eine konstante, kompakte Zusammenfassung anzeigen.
    Write-Log -Message ''
    Write-Log -Message 'BEZIEHUNGEN'
    Write-Log -Message '-----------'
    Write-Log -Message ''
    Write-Log -Message "Master-Tenant:       $GoverningTenantFqdn"

    if ($GovernedTenantFqdn) {
        Write-Log -Message "Member-Filter:       $memberLabel"
        Write-Log -Message "Member-FQDN:         $GovernedTenantFqdn"
        Write-Log -Message "Member-Tenant-ID:    $GovernedTenantId"
    }
    else {
        Write-Log -Message 'Member-Filter:       Alle konfigurierten Member'
    }

    Write-Log -Message "Statusfilter:        $statusText"
    Write-Log -Message "Gefundene Beziehungen: $($items.Count)"

    if ($items.Count -eq 0) {
        Write-Log -Message ''
        Write-Log -Message 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        return
    }

    # Template-Namen nur aus der bereits geladenen ID-Liste bzw. vorhandenen Snapshot-Feldern auflösen.
    for ($index = 0; $index -lt $items.Count; $index++) {
        $item = $items[$index]
        $policy = Get-RelationshipPolicy -Relationship $item
        $snapshot = Get-SafeProperty -InputObject $item -Name 'policySnapshot'
        $templateName = [string] (
            Get-GovernanceTemplateAssignmentValue -InputObject $snapshot -Name @(
                'templateDisplayName'
                'policyDisplayName'
                'displayName'
            )
        )

        if (
            [string]::IsNullOrWhiteSpace($templateName) -and
            $TemplateDisplayName.ContainsKey([string] $policy.PolicyId)
        ) {
            $templateName = [string] $TemplateDisplayName[[string] $policy.PolicyId]
        }

        if ([string]::IsNullOrWhiteSpace($templateName)) {
            $itemStatus = [string] (Get-SafeProperty -InputObject $item -Name 'status')
            $templateName = if ([string]::Equals($itemStatus, 'terminated', [System.StringComparison]::OrdinalIgnoreCase)) {
                'Nicht mehr vorhanden'
            }
            else {
                'Nicht verfügbar'
            }
        }

        $id = [string] (Get-SafeProperty -InputObject $item -Name 'id')
        $status = [string] (Get-SafeProperty -InputObject $item -Name 'status')
        $governedName = [string] (Get-SafeProperty -InputObject $item -Name 'governedTenantName')
        $governedId = [string] (Get-SafeProperty -InputObject $item -Name 'governedTenantId')
        $memberText = if ($governedName) { $governedName } else { $governedId }
        $createdValue = Get-GovernanceTemplateAssignmentValue -InputObject $item -Name @('creationDateTime', 'createdDateTime')
        $createdUtc = ConvertTo-UtcDateTime -Value $createdValue
        $createdText = if ($null -ne $createdUtc) {
            '{0:dd.MM.yyyy HH:mm} Uhr' -f $createdUtc.ToLocalTime()
        }
        else {
            'Nicht verfügbar'
        }

        Write-Log -Message ''
        Write-Log -Message "[$($index + 1)] $templateName"
        Write-Log -Indent 1 -Message "Beziehung-ID: $id"
        Write-Log -Indent 1 -Message "Status:        $status"
        Write-Log -Indent 1 -Message "Member:        $memberText"
        Write-Log -Indent 1 -Message "Tenant-ID:     $governedId"
        Write-Log -Indent 1 -Message "Template:      $templateName"
        Write-Log -Indent 1 -Message "Template-ID:   $($policy.PolicyId)"
        Write-Log -Indent 1 -Message "Version:       $(Get-VersionText -Value $policy.Version)"
        Write-Log -Indent 1 -Message "Erstellt:      $createdText"
    }
}

function Write-GovernanceRelationshipInventory {
    <#
    .SYNOPSIS
    Rendert das normalisierte finale Beziehungsinventar kompakt für einen oder alle konfigurierten Member.

    .DESCRIPTION
    Diese rein lesende Präsentationsfunktion gehört ausschließlich zum aktivierten sichtbaren Menüpunkt [3]. Sie zeigt
    normalisierte Inventarobjekte aus Get-GovernanceRelationship.ps1 in konfigurierte Member-Reihenfolge, sortiert
    Beziehungen innerhalb jedes Members deterministisch und unterscheidet Einzel-Member-, Mehr-Member- und Leerlauf.
    Sie liest keine zusätzlichen Graph-Ressourcen, verändert keine Rückgabeobjekte und klassifiziert keine Beziehungen.

    .PARAMETER Member
    Geordnete konfigurierte Member-Metadaten für die Gruppierung.

    .PARAMETER SelectedMember
    Optional genau ein ausgewähltes Member-Metadatenobjekt für die Einzel-Member-Ansicht.

    .PARAMETER RelationshipStatus
    Wirksamer Statusfilter Active, Terminated oder All.

    .PARAMETER Relationship
    Normalisierte Inventarobjekte aus ConvertTo-GovernanceRelationshipInventoryObject.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    OriginalObject bleibt in den Fachobjekten erhalten; diese Funktion verwendet nur die vorbereiteten stabilen Felder.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Member = @(),

        [AllowNull()]
        [object] $SelectedMember = $null,

        [ValidateSet('Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = 'Active',

        [AllowEmptyCollection()]
        [object[]] $Relationship = @()
    )

    $members = @($Member | Where-Object { $null -ne $_ })
    $items = @($Relationship | Where-Object { $null -ne $_ })
    $statusText = switch ($RelationshipStatus) {
        'Active' { 'Aktiv' }
        'Terminated' { 'Beendet' }
        'All' { 'Alle' }
    }

    Write-Log -Message ''
    Write-Log -Message 'GOVERNANCE-BEZIEHUNGEN'
    Write-Log -Message '----------------------'
    Write-Log -Message ''

    if ($null -ne $SelectedMember) {
        $selectedName = [string] (
            Get-SafeProperty -InputObject $SelectedMember -Name 'MemberName' -Default (
                Get-SafeProperty -InputObject $SelectedMember -Name 'MemberTenantFqdn'
            )
        )
        $selectedFqdn = [string] (
            Get-SafeProperty -InputObject $SelectedMember -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $SelectedMember -Name 'TenantPrimaryDomain'
            )
        )
        $selectedTenantId = [string] (Get-SafeProperty -InputObject $SelectedMember -Name 'TenantId')
        $firstRelationship = @($items | Select-Object -First 1)
        $relationshipMemberName = if ($firstRelationship.Count -gt 0) {
            [string] (Get-SafeProperty -InputObject $firstRelationship[0] -Name 'MemberName')
        }
        else {
            ''
        }

        if (
            [string]::IsNullOrWhiteSpace($selectedName) -or
            [string]::Equals($selectedName, $selectedFqdn, [System.StringComparison]::OrdinalIgnoreCase)
        ) {
            if (-not [string]::IsNullOrWhiteSpace($relationshipMemberName)) {
                $selectedName = $relationshipMemberName
            }
        }

        Write-Log -Message "Member:           $selectedName"
        Write-Log -Message "Member-FQDN:      $selectedFqdn"
        Write-Log -Message "Member-Tenant-ID: $selectedTenantId"
    }
    else {
        Write-Log -Message "Konfigurierte Member: $($members.Count)"
    }

    Write-Log -Message "Statusfilter:     $statusText"
    Write-Log -Message "Gefundene Beziehungen: $($items.Count)"

    if ($items.Count -eq 0) {
        Write-Log -Message ''

        if ($null -ne $SelectedMember) {
            Write-Log -Message 'Für diesen Member entsprechen keine Governance-Beziehungen dem ausgewählten Filter.'
        }
        else {
            Write-Log -Message 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        }

        return
    }

    $writeItem = {
        param(
            [Parameter(Mandatory)]
            [object] $Item,

            [Parameter(Mandatory)]
            [string] $Number,

            [ValidateRange(0, 3)]
            [int] $Indent = 0
        )

        $templateName = [string] (
            Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateDisplayName' -Default (
                Get-SafeProperty -InputObject $Item -Name 'DisplayName'
            )
        )
        $versionText = Get-VersionText -Value (Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateVersion')
        $status = [string] (Get-SafeProperty -InputObject $Item -Name 'Status')
        $created = Get-SafeProperty -InputObject $Item -Name 'CreatedDateTime'
        $createdText = if ($null -ne $created) {
            '{0:dd.MM.yyyy HH:mm} Uhr' -f ([DateTime] $created).ToLocalTime()
        }
        else {
            'Nicht verfügbar'
        }

        Write-Log -Message ''
        Write-Log -Indent $Indent -Message "[$Number] $templateName | Version $versionText | Status: $status"
        Write-Log -Indent ($Indent + 1) -Message "Beziehung-ID: $(Get-SafeProperty -InputObject $Item -Name 'RelationshipId')"
        Write-Log -Indent ($Indent + 1) -Message "Template-ID:  $(Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateId')"
        Write-Log -Indent ($Indent + 1) -Message "Erstellt:     $createdText"
    }

    if ($members.Count -eq 0) {
        $orderedWithoutMemberMetadata = @(
            $items |
                Sort-Object -Property PolicyTemplateDisplayName, PolicyTemplateVersion, RelationshipId
        )

        for ($index = 0; $index -lt $orderedWithoutMemberMetadata.Count; $index++) {
            & $writeItem -Item $orderedWithoutMemberMetadata[$index] -Number ([string] ($index + 1))
        }

        return
    }

    if ($null -ne $SelectedMember) {
        $ordered = @(
            $items |
                Sort-Object -Property PolicyTemplateDisplayName, PolicyTemplateVersion, RelationshipId
        )

        for ($index = 0; $index -lt $ordered.Count; $index++) {
            & $writeItem -Item $ordered[$index] -Number ([string] ($index + 1))
        }

        return
    }

    $groupedItems = [System.Collections.Generic.List[object]]::new()

    for ($memberIndex = 0; $memberIndex -lt $members.Count; $memberIndex++) {
        $groupedItems.Add([System.Collections.Generic.List[object]]::new())
    }

    foreach ($relationshipItem in $items) {
        for ($memberIndex = 0; $memberIndex -lt $members.Count; $memberIndex++) {
            $memberEntry = $members[$memberIndex]
            $memberTenantId = [string] (Get-SafeProperty -InputObject $memberEntry -Name 'TenantId')
            $memberFqdn = [string] (
                Get-SafeProperty -InputObject $memberEntry -Name 'MemberTenantFqdn' -Default (
                    Get-SafeProperty -InputObject $memberEntry -Name 'TenantPrimaryDomain'
                )
            )
            $relationshipTenantId = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'GovernedTenantId')
            $relationshipFqdn = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'MemberTenantFqdn')
            $matchesMember = (
                -not [string]::IsNullOrWhiteSpace($memberTenantId) -and
                [string]::Equals(
                    $relationshipTenantId,
                    $memberTenantId,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            ) -or (
                -not [string]::IsNullOrWhiteSpace($memberFqdn) -and
                [string]::Equals(
                    $relationshipFqdn,
                    $memberFqdn,
                    [System.StringComparison]::OrdinalIgnoreCase
                )
            )

            if ($matchesMember) {
                $groupedItems[$memberIndex].Add($relationshipItem)
                break
            }
        }
    }

    $memberPosition = 0

    for ($memberIndex = 0; $memberIndex -lt $members.Count; $memberIndex++) {
        $memberEntry = $members[$memberIndex]
        $memberFqdn = [string] (
            Get-SafeProperty -InputObject $memberEntry -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $memberEntry -Name 'TenantPrimaryDomain'
            )
        )
        $memberItems = @(
            $groupedItems[$memberIndex] |
                Sort-Object -Property PolicyTemplateDisplayName, PolicyTemplateVersion, RelationshipId
        )

        if ($memberItems.Count -eq 0) {
            continue
        }

        $memberPosition++
        $memberName = [string] (
            Get-SafeProperty -InputObject $memberEntry -Name 'MemberName' -Default $memberFqdn
        )
        $relationshipMemberName = [string] (
            Get-SafeProperty -InputObject $memberItems[0] -Name 'MemberName'
        )

        if (
            ([string]::IsNullOrWhiteSpace($memberName) -or
                [string]::Equals($memberName, $memberFqdn, [System.StringComparison]::OrdinalIgnoreCase)) -and
            -not [string]::IsNullOrWhiteSpace($relationshipMemberName)
        ) {
            $memberName = $relationshipMemberName
        }

        $countLabel = switch ($RelationshipStatus) {
            'Active' { 'Aktive Beziehungen' }
            'Terminated' { 'Beendete Beziehungen' }
            'All' { 'Beziehungen' }
        }
        Write-Log -Message ''
        Write-Log -Message "[$memberPosition] $memberName | $memberFqdn"
        Write-Log -Indent 1 -Message "${countLabel}: $($memberItems.Count)"

        for ($relationshipIndex = 0; $relationshipIndex -lt $memberItems.Count; $relationshipIndex++) {
            & $writeItem -Item $memberItems[$relationshipIndex] -Number ("$memberPosition.$($relationshipIndex + 1)") -Indent 1
        }
    }
}

function Write-TerminationCandidateList {
    <#
    .SYNOPSIS
    Gibt gefundene verwaiste (Orphan) oder leere (Empty) Beziehungskandidaten auf der Konsole aus.

    .DESCRIPTION
    Diese Darstellungsfunktion bereitet die Ergebnisse von Find-GovernanceRelationshipCandidate.ps1 lesbar für den
    Operator auf. Sie zeigt je Member und Kandidat Beziehungs-ID, Klassifikation (Orphan oder Empty), policyId,
    Template-Namen und gewährte Snapshot-Rollen an. Sie arbeitet rein lesend im Speicher, stellt keine Rückfragen,
    ruft Microsoft Graph nicht auf und verändert weder Kandidatenobjekte noch Tenant-Zustände.

    .PARAMETER Member
    Der FQDN des untersuchten Member-Tenants.

    .PARAMETER Candidate
    Die von Get-TerminationCandidate ermittelten Kandidatenobjekte.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Reine Discovery-Ausgabe; das eigentliche Beenden erfolgt ausschließlich über
    Remove-GovernanceRelationshipCandidate.ps1 oder Invoke-TerminationPhase.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [AllowEmptyCollection()]
        [object[]] $Candidate = @()
    )

    $items = @($Candidate | Where-Object { $null -ne $_ })

    if ($items.Count -eq 0) {
        Write-Log -Symbol Done -Message "${Member}: Keine verwaisten (Orphan) oder leeren (Empty) Beziehungen gefunden."
        return
    }

    Write-Log -Level WARN -Message "${Member}: $($items.Count) Kandidat(en) zum Beenden gefunden (Orphan oder Empty):"

    foreach ($item in $items) {
        $dot = $script:ConsoleDot
        $rolesText = if (@($item.RoleNames).Count -gt 0) { @($item.RoleNames) -join ', ' } else { 'keine' }
        Write-Log -Level WARN -Indent 1 -Message (
            "$($item.Id) $dot $($item.Kind) $dot policyId $($item.PolicyId) $dot " +
            "Template $(Get-TerminationTemplateText -Candidate $item) $dot Rollen: $rolesText"
        )
    }
}

# ---------------------------------------------------------------------------
# Sichtbare Option [6]: Umfang, Bereinigungsplan, Auswirkungen, Einzelbestätigung und Ergebnis
# ---------------------------------------------------------------------------

function Write-GovernanceCleanupHeading {
    <#
    .SYNOPSIS
    Schreibt eine Abschnittsüberschrift der sichtbaren Option [6] mit passender Unterstreichung.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gliedert die Bereinigung in die festen Abschnitte BEREINIGUNGSPLAN,
    MEMBER-AUTHENTIFIZIERUNG, KANDIDAT PRÜFEN, AUSWIRKUNGEN, BEENDIGUNG BESTÄTIGEN, BEZIEHUNG BEENDEN, BEENDIGUNG
    PRÜFEN und BEREINIGUNGSERGEBNIS. Sie verwendet keine Überschriften des Onboardings oder der Aktualisierung, ruft
    Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Title
    Überschriftstext in Großbuchstaben.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Die Unterstreichung besitzt exakt die Länge der Überschrift.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title
    )

    $underline = '-' * $Title.Length
    Write-Log -Message ''
    Write-Log -Message $Title
    Write-Log -Message $underline
}

function Format-GovernanceCleanupImpactText {
    <#
    .SYNOPSIS
    Fasst den Auswirkungs-Snapshot eines Bereinigungs-Items in einer kompakten Planzeile zusammen.

    .DESCRIPTION
    Diese reine Formatierungsfunktion der Option [6] beschreibt für die Zeile "Entfernung" des Bereinigungsplans die
    Rollen (mit Gruppen) und Anwendungen, die eine Beziehung über ihren gespeicherten policySnapshot bereitstellt. Ein
    nicht lesbarer Snapshot wird ausdrücklich als nicht lesbar ausgewiesen und nie als "keine Zuweisungen". Kein
    Graph-Aufruf.

    .PARAMETER Impact
    Objekt aus Get-GovernanceRelationshipImpact oder $null.

    .OUTPUTS
    System.String. Kompakte Beschreibung der Entfernung.

    .NOTES
    Die vollständige Detailansicht folgt vor jeder Einzelbestätigung unter AUSWIRKUNGEN.
    #>
    param(
        [AllowNull()]
        [object] $Impact
    )

    if ($null -eq $Impact) {
        return 'Auswirkung nicht verfügbar'
    }

    if (-not [bool] (Get-SafeProperty -InputObject $Impact -Name 'SnapshotReadable' -Default $false)) {
        return "Snapshot nicht lesbar: $([string] (Get-SafeProperty -InputObject $Impact -Name 'SnapshotIssue'))"
    }

    $roleParts = @(
        foreach ($roleAssignment in @(Get-SafeArray -InputObject $Impact -Name 'RoleAssignments')) {
            $roleLabels = @(
                foreach ($roleTemplate in @(Get-SafeArray -InputObject $roleAssignment -Name 'RoleTemplates')) {
                    if ($roleTemplate.Name) { [string] $roleTemplate.Name } else { [string] $roleTemplate.Id }
                }
            )
            $groupLabel = if ($roleAssignment.GroupName) {
                [string] $roleAssignment.GroupName
            }
            elseif ($roleAssignment.GroupId) {
                [string] $roleAssignment.GroupId
            }
            else {
                'Gruppe unbekannt'
            }

            "$($roleLabels -join ', ') (Gruppe $groupLabel)"
        }
    )
    $applicationParts = @(
        foreach ($applicationAssignment in @(Get-SafeArray -InputObject $Impact -Name 'ApplicationAssignments')) {
            $applicationLabel = if ($applicationAssignment.DisplayName) {
                [string] $applicationAssignment.DisplayName
            }
            else {
                [string] $applicationAssignment.AppId
            }

            "$applicationLabel ($($applicationAssignment.AppId))"
        }
    )
    $roleText = if ($roleParts.Count -gt 0) { $roleParts -join '; ' } else { 'keine Rollenzuweisungen' }
    $applicationText = if ($applicationParts.Count -gt 0) { $applicationParts -join '; ' } else { 'keine Anwendungen' }

    return "Rollen: $roleText | Anwendungen: $applicationText"
}

function Write-GovernanceRelationshipCleanupPlan {
    <#
    .SYNOPSIS
    Rendert den rein lesenden BEREINIGUNGSPLAN der Option [6] und liefert die tatsächlich angezeigten Zähler.

    .DESCRIPTION
    Diese Darstellungsfunktion wird vor jeder Planfreigabe und vor jeder Member-Anmeldung aufgerufen. Kopfzähler und
    Member-Zeilen stammen aus Get-GovernanceRelationshipCleanupPlanOverview und damit aus derselben Items-Sammlung wie
    die Ausführung. Für jeden Member mit Befund werden Orphan, Empty, Blockiert und Ausgeschlossen sowie jedes
    Kandidaten-, blockierte und ausgeschlossene Item mit Beziehungs-ID, Template-ID, Version, Status, createdType,
    Erstellungszeit, Begründung und Entfernungsumfang angezeigt; OtherGroup erscheint mit "Keine Änderung durch Option
    [6]". NotApplicable-Items (etwa Current) werden nicht einzeln angezeigt. Die Funktion verändert weder Plan noch
    Tenant und ruft Microsoft Graph nicht auf.

    .PARAMETER MemberPlan
    Ergebnisse aus New-GovernanceRelationshipCleanupPlan.

    .OUTPUTS
    PSCustomObject mit den angezeigten Zählern Candidates, Orphan, Empty, Blocked und Excluded.

    .NOTES
    Die zurückgegebenen Zähler prüft Test-GovernanceRelationshipCleanupPlanConsistency gegen den Plan; eine Abweichung
    unterdrückt [F].
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $MemberPlan = @()
    )

    $planOverview = Get-GovernanceRelationshipCleanupPlanOverview -MemberPlan $MemberPlan
    $rendered = [ordered]@{ Candidates = 0; Orphan = 0; Empty = 0; Blocked = 0; Excluded = 0 }
    $formatLine = {
        param(
            [string] $Label,

            [AllowNull()]
            [object] $Value,

            [int] $Width
        )

        $Label.PadRight([Math]::Max($Width, $Label.Length + 1)) + [string] $Value
    }

    Write-GovernanceCleanupHeading -Title 'BEREINIGUNGSPLAN'
    Write-Log -Message ''

    foreach ($summaryEntry in @(
            @{ Label = 'Ausgewählte Member:'; Value = $planOverview.SelectedMembers }
            @{ Label = 'Member mit Kandidaten:'; Value = $planOverview.MembersWithCandidates }
            @{ Label = 'Kandidaten insgesamt:'; Value = $planOverview.CandidatesTotal }
            @{ Label = 'Orphan:'; Value = $planOverview.Orphan }
            @{ Label = 'Empty:'; Value = $planOverview.Empty }
            @{ Label = 'Blockierte Elemente:'; Value = $planOverview.BlockedItems }
            @{ Label = 'Ausgeschlossene Elemente:'; Value = $planOverview.ExcludedItems }
        )) {
        Write-Log -Message (& $formatLine $summaryEntry.Label $summaryEntry.Value 26)
    }

    if ([int] $planOverview.FailedMembers -gt 0) {
        Write-Log -Level WARN -Message (& $formatLine 'Fehlgeschlagene Member:' $planOverview.FailedMembers 26)
    }

    $memberNumber = 0

    foreach ($planRow in @($planOverview.MemberRows)) {
        $rowItemCount = [int] $planRow.CandidateCount + [int] $planRow.BlockedCount + [int] $planRow.ExcludedCount

        if ($rowItemCount -eq 0 -and -not [bool] $planRow.Failed) {
            continue
        }

        $memberNumber++
        Write-Log -Message ''
        Write-Log -Message "[$memberNumber] $(Format-GovernanceMemberIdentity -Identity $planRow)"

        if ([bool] $planRow.Failed) {
            Write-Log -Level ERROR -Indent 2 -Message "Fehler: $($planRow.Error)"
        }

        if ($rowItemCount -eq 0) {
            continue
        }

        Write-Log -Indent 2 -Message "Orphan: $($planRow.Orphan)"
        Write-Log -Indent 2 -Message "Empty:  $($planRow.Empty)"
        Write-Log -Indent 2 -Message "Blockiert: $($planRow.BlockedCount)"
        Write-Log -Indent 2 -Message "Ausgeschlossen: $($planRow.ExcludedCount)"

        $displayItems = @(
            @($planRow.Candidates)
            @($planRow.Blocked)
            @($planRow.Excluded)
        )

        for ($itemIndex = 0; $itemIndex -lt $displayItems.Count; $itemIndex++) {
            $displayItem = $displayItems[$itemIndex]
            $marker = "[$memberNumber.$($itemIndex + 1)]"
            $detailPrefix = ' ' * ($marker.Length + 1)
            $category = [string] $displayItem.Category
            $itemTitle = [string] $displayItem.TemplateDisplayName
            $relationshipText = [string] $displayItem.RelationshipId
            $templateIdText = [string] $displayItem.PolicyTemplateId

            if ([string]::IsNullOrWhiteSpace($itemTitle)) {
                $itemTitle = if ([string]::IsNullOrWhiteSpace($templateIdText)) { 'Member-Befund' } else { 'Nicht verfügbar' }
            }

            $detailLines = [System.Collections.Generic.List[string]]::new()

            if ($category -eq 'Candidate') {
                $rendered.Candidates++

                if ([string] $displayItem.CandidateType -eq 'Orphan') {
                    $rendered.Orphan++
                }
                else {
                    $rendered.Empty++
                }

                $createdText = if ($null -ne $displayItem.RelationshipCreatedDateTime) {
                    Format-UtcAndLocalTime -Utc $displayItem.RelationshipCreatedDateTime
                }
                else {
                    'nicht verfügbar'
                }
                $detailLines.Add((& $formatLine 'Typ:' $displayItem.CandidateType 17))
                $detailLines.Add((& $formatLine 'Beziehung-ID:' $relationshipText 17))
                $detailLines.Add((& $formatLine 'Template-ID:' $templateIdText 17))
                $detailLines.Add((& $formatLine 'Version:' (Get-VersionText -Value $displayItem.PolicyTemplateVersion) 17))
                $detailLines.Add((& $formatLine 'Status:' $displayItem.InitialRelationshipStatus 17))
                $detailLines.Add((& $formatLine 'CreatedType:' $displayItem.CreatedType 17))
                $detailLines.Add((& $formatLine 'Erstellt:' $createdText 17))
                $detailLines.Add((& $formatLine 'Begründung:' $displayItem.EligibilityReason 17))
                $detailLines.Add((& $formatLine 'Entfernung:' (Format-GovernanceCleanupImpactText -Impact $displayItem.Impact) 17))
            }
            elseif ($category -eq 'Blocked') {
                $rendered.Blocked++
                $stateText = if ($displayItem.CandidateType) { [string] $displayItem.CandidateType } else { [string] $displayItem.RelationshipState }
                $detailLines.Add((& $formatLine 'Kategorie:' 'Blockiert' 17))

                if (-not [string]::IsNullOrWhiteSpace($stateText)) {
                    $detailLines.Add((& $formatLine 'Zustand:' $stateText 17))
                }

                if ($relationshipText) {
                    $detailLines.Add((& $formatLine 'Beziehung-ID:' $relationshipText 17))
                }

                if ($templateIdText) {
                    $detailLines.Add((& $formatLine 'Template-ID:' $templateIdText 17))
                }

                $detailLines.Add((& $formatLine 'Grund:' $displayItem.EligibilityReason 17))
                $detailLines.Add((& $formatLine 'Code:' $displayItem.BlockReasonCode 17))

                if ($displayItem.Recommendation) {
                    $detailLines.Add((& $formatLine 'Nächster Schritt:' $displayItem.Recommendation 17))
                }
            }
            else {
                $rendered.Excluded++
                $detailLines.Add((& $formatLine 'Kategorie:' "Ausgeschlossen | $($displayItem.ExcludeReasonCode)" 17))

                if ($relationshipText) {
                    $detailLines.Add((& $formatLine 'Beziehung-ID:' $relationshipText 17))
                }

                if ($templateIdText) {
                    $detailLines.Add((& $formatLine 'Template-ID:' $templateIdText 17))
                }

                $detailLines.Add((& $formatLine 'Grund:' $displayItem.EligibilityReason 17))
                $detailLines.Add((& $formatLine 'Aktion:' 'Keine Änderung durch Option [6]' 17))

                if ($displayItem.Recommendation -and [string] $displayItem.Recommendation -ne 'Keine Änderung durch Option [6].') {
                    $detailLines.Add((& $formatLine 'Empfehlung:' $displayItem.Recommendation 17))
                }
            }

            Write-Log -Message ''
            Write-Log -Indent 2 -Message "$marker $itemTitle"

            foreach ($detailLine in $detailLines) {
                Write-Log -Indent 2 -Message ($detailPrefix + $detailLine)
            }
        }
    }

    return [pscustomobject] $rendered
}

function Read-GovernanceCleanupPlanDecision {
    <#
    .SYNOPSIS
    Fragt nach dem vollständig angezeigten Bereinigungsplan [F] Mit Einzelbestätigungen fortfahren oder [A] Abbrechen.

    .DESCRIPTION
    Diese reine Konsolenentscheidung der sichtbaren Option [6] beendet keine Beziehung: [F] erlaubt ausschließlich
    Member-Anmeldung, sofortige Revalidierung und die getippte Einzelbestätigung je Kandidat. Ungültige Eingaben werden
    wiederholt; eine nicht lesbare Eingabe, ein Lesefehler der Host-Oberfläche oder eine nicht interaktive Sitzung gilt
    als Abbrechen. Die Funktion ruft weder Engine noch Microsoft Graph auf.

    .PARAMETER Overview
    Planübersicht aus Get-GovernanceRelationshipCleanupPlanOverview für den Hinweis auf die Kandidatenzahl.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. Continue oder Abort.

    .NOTES
    Kein ShouldProcess: -Confirm:$false führt nie zu dieser Abfrage und gilt nie als Zustimmung.
    #>
    param(
        [AllowNull()]
        [object] $Overview = $null,

        [AllowNull()]
        [object] $HostUi = $null
    )

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        return 'Abort'
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    $candidateCount = [int] (Get-SafeProperty -InputObject $Overview -Name 'CandidatesTotal' -Default 0)
    Write-GovernanceCleanupHeading -Title 'PLAN BESTÄTIGEN'
    Write-Log -Message ''
    Write-Log -Message (
        "Hinweis: [F] beendet keine Beziehung. Es folgen Member-Anmeldung, erneute Prüfung und für jeden der " +
        "$candidateCount Kandidaten eine eigene getippte Bestätigung."
    )
    Write-Log -Message ''

    foreach ($line in @('[F] Mit Einzelbestätigungen fortfahren', '[A] Abbrechen')) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        Write-Log -Symbol Wait -Message 'Auswahl eingeben:'

        try {
            $rawAnswer = $ui.ReadLine()
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            throw
        }
        catch {
            Write-Log -Level WARN -Message (
                'Die Eingabe konnte nicht gelesen werden; der Bereinigungsplan wird abgebrochen: ' +
                (Protect-SensitiveText -Value $_.Exception.Message)
            )

            return 'Abort'
        }

        if ($null -eq $rawAnswer) {
            return 'Abort'
        }

        switch (([string] $rawAnswer).Trim().ToUpperInvariant()) {
            'F' { return 'Continue' }
            'A' { return 'Abort' }
        }

        Write-Log -Level WARN -Message 'Bitte [F] Mit Einzelbestätigungen fortfahren oder [A] Abbrechen auswählen.'
    }
}

function Write-GovernanceCleanupCandidateImpact {
    <#
    .SYNOPSIS
    Zeigt vor der Einzelbestätigung unter AUSWIRKUNGEN exakt, was die Beziehung bereitstellt, samt typischer Warnung.

    .DESCRIPTION
    Diese Darstellungsfunktion der sichtbaren Option [6] gibt den frisch revalidierten Auswirkungs-Snapshot vollständig
    aus: Member-Identität, Beziehungs- und Template-ID, Version, Status, createdType, Erstellungszeit,
    governedTenantCanTerminate (geliefert, false oder nicht geliefert), jede Rollenzuweisung mit Rollen- und Gruppen-ID,
    jede Anwendung mit App-ID, Service-Principal-Objekt-ID und Berechtigungen sowie die verbleibende Rollenabdeckung.
    Danach folgt die unterschiedliche Warnung VERWAISTE BEZIEHUNG beziehungsweise LEERE BEZIEHUNG. Kein Graph-Aufruf.

    .PARAMETER Item
    Kandidaten-Item mit aktualisiertem Impact.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Für Orphan wird nie ein gelöschter Templatename erfunden; angezeigt wird "Nicht mehr vorhandenes Template".
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $impact = $Item.Impact
    $formatLine = {
        param(
            [string] $Label,

            [AllowNull()]
            [object] $Value
        )

        $Label.PadRight(18) + [string] $Value
    }
    $memberIdText = [string] $Item.MemberTenantId
    $memberText = Format-GovernanceMemberIdentity -Identity $Item
    $createdText = if ($null -ne (Get-SafeProperty -InputObject $impact -Name 'RelationshipCreatedDateTime')) {
        Format-UtcAndLocalTime -Utc $impact.RelationshipCreatedDateTime
    }
    else {
        'nicht verfügbar'
    }
    $terminateText = switch ([string] (Get-SafeProperty -InputObject $impact -Name 'GovernedTenantCanTerminateState')) {
        'True' { 'ja (governedTenantCanTerminate = true)' }
        'False' { 'nein (governedTenantCanTerminate = false)' }
        'Malformed' { 'ungültiges Format' }
        default { 'nicht geliefert (governedTenantCanTerminate fehlt im policySnapshot; Microsoft Graph entscheidet beim PATCH)' }
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add((& $formatLine 'Member:' "$memberText ($memberIdText)"))
    $lines.Add((& $formatLine 'Beziehung-ID:' $Item.RelationshipId))
    $lines.Add((& $formatLine 'Typ:' $Item.CandidateType))
    $lines.Add((& $formatLine 'Template:' $Item.TemplateDisplayName))
    $lines.Add((& $formatLine 'Template-ID:' (Get-SafeProperty -InputObject $impact -Name 'PolicyTemplateId')))
    $lines.Add((& $formatLine 'Version:' (Get-VersionText -Value (Get-SafeProperty -InputObject $impact -Name 'PolicyTemplateVersion'))))
    $lines.Add((& $formatLine 'Status:' (Get-SafeProperty -InputObject $impact -Name 'RelationshipStatus')))
    $lines.Add((& $formatLine 'CreatedType:' (Get-SafeProperty -InputObject $impact -Name 'CreatedType')))
    $lines.Add((& $formatLine 'Erstellt:' $createdText))
    $lines.Add((& $formatLine 'Beendbar:' $terminateText))

    if (-not [bool] (Get-SafeProperty -InputObject $impact -Name 'SnapshotReadable' -Default $false)) {
        $lines.Add((& $formatLine 'Snapshot:' "nicht lesbar: $(Get-SafeProperty -InputObject $impact -Name 'SnapshotIssue')"))
    }
    else {
        $roleAssignments = @(Get-SafeArray -InputObject $impact -Name 'RoleAssignments')

        if ($roleAssignments.Count -eq 0) {
            $lines.Add((& $formatLine 'Rollen:' 'keine Rollenzuweisungen im policySnapshot'))
        }

        foreach ($roleAssignment in $roleAssignments) {
            $roleLabels = @(
                foreach ($roleTemplate in @(Get-SafeArray -InputObject $roleAssignment -Name 'RoleTemplates')) {
                    $roleName = if ($roleTemplate.Name) { [string] $roleTemplate.Name } else { 'Name nicht geliefert' }
                    "$roleName (Rollen-ID $($roleTemplate.Id))"
                }
            )
            $groupName = if ($roleAssignment.GroupName) { [string] $roleAssignment.GroupName } else { 'Name nicht geliefert' }
            $groupId = if ($roleAssignment.GroupId) { [string] $roleAssignment.GroupId } else { 'nicht geliefert' }
            $lines.Add((& $formatLine 'Rollen:' "$($roleLabels -join ', ') | Gruppe $groupName (Gruppen-ID $groupId)"))
        }

        $applicationAssignments = @(Get-SafeArray -InputObject $impact -Name 'ApplicationAssignments')

        if ($applicationAssignments.Count -eq 0) {
            $lines.Add((& $formatLine 'Anwendungen:' 'keine Anwendungen im policySnapshot'))
        }

        foreach ($applicationAssignment in $applicationAssignments) {
            $applicationName = if ($applicationAssignment.DisplayName) { [string] $applicationAssignment.DisplayName } else { 'Name nicht geliefert' }
            $lines.Add((& $formatLine 'Anwendung:' "$applicationName | App-ID $($applicationAssignment.AppId) | Objekt-ID $($applicationAssignment.ObjectId)"))

            foreach ($permission in @(Get-SafeArray -InputObject $applicationAssignment -Name 'Permissions')) {
                $lines.Add((& $formatLine 'Berechtigung:' (
                            "resourceAppId $($permission.ResourceAppId) | $($permission.PermissionName) " +
                            "(ID $($permission.PermissionId), Typ $($permission.PermissionType))"
                        )))
            }
        }
    }

    $retained = @(Get-SafeArray -InputObject $impact -Name 'RolesRetainedByOtherRelationships')
    $removed = @(Get-SafeArray -InputObject $impact -Name 'RolesRemoved')
    $lines.Add((& $formatLine 'Weiter gewährt:' $(if ($retained.Count -gt 0) { $retained -join ', ' } else { 'keine' })))
    $lines.Add((& $formatLine 'Entfällt:' $(if ($removed.Count -gt 0) { $removed -join ', ' } else { 'keine' })))

    if ([bool] (Get-SafeProperty -InputObject $impact -Name 'IsCarrier' -Default $false)) {
        $carrierRoles = @(Get-SafeArray -InputObject $impact -Name 'CarrierRoles') -join ', '
        $lines.Add((& $formatLine 'Hinweis:' "Die Beziehung trägt die Rolle der aktuellen Sitzung ($carrierRoles, Delegation) und wird zuletzt verarbeitet."))
    }

    if ([bool] (Get-SafeProperty -InputObject $impact -Name 'IsLastNonDefaultRelationship' -Default $false)) {
        $lines.Add((& $formatLine 'Warnung:' "Dies ist die letzte aktive Beziehung außer '$($script:DefaultTemplateId)'."))
    }

    Write-GovernanceCleanupHeading -Title 'AUSWIRKUNGEN'
    Write-Log -Message ''

    foreach ($line in $lines) {
        Write-Log -Message $line
    }

    $warningLines = if ([string] $Item.CandidateType -eq 'Orphan') {
        @(
            'VERWAISTE BEZIEHUNG'
            '-------------------'
            ''
            'Das Governance Policy Template existiert im Master nicht mehr.'
            ''
            'Die aktive Beziehung kann über ihren gespeicherten Policy-Snapshot weiterhin'
            'Rollen oder Anwendungen im Member-Tenant bereitstellen.'
            ''
            'Die Beendigung entfernt diese aktive Governance-Beziehung.'
        )
    }
    else {
        @(
            'LEERE BEZIEHUNG'
            '---------------'
            ''
            'Das aktuelle Governance Policy Template enthält keine Rollen- oder'
            'Anwendungszuweisungen.'
            ''
            'Die aktive Beziehung und ihr gespeicherter Policy-Snapshot werden vor der'
            'Beendigung vollständig angezeigt.'
        )
    }

    Write-Log -Message ''

    foreach ($warningLine in $warningLines) {
        Write-Log -Message $warningLine
    }
}

function Read-GovernanceCleanupCandidateConfirmation {
    <#
    .SYNOPSIS
    Liest die getippte Einzelbestätigung eines Bereinigungskandidaten mit A (ablehnen), S (anhalten) und ? (Hilfe).

    .DESCRIPTION
    Diese Konsolenfunktion der sichtbaren Option [6] zeigt BEENDIGUNG BESTÄTIGEN mit Member, Kandidatentyp und
    vollständiger Beziehungs-ID. Nur die ersten acht Zeichen der Beziehungs-ID bestätigen die Beendigung genau dieser
    Beziehung; Leerraum wird entfernt und die Groß-/Kleinschreibung nicht beachtet. Eine falsche Eingabe warnt und
    wiederholt, A lehnt genau diesen Kandidaten ab, S hält den gesamten Bereinigungslauf an und ? zeigt die Hilfe. Enter,
    J, Sammelantworten oder eine nicht lesbare Eingabe beenden nie etwas; eine nicht lesbare Eingabe hält den Lauf an.
    Gespeichert wird ausschließlich das bestätigte Präfix, nie weitere Eingaben. Kein Graph-Aufruf.

    .PARAMETER Item
    Kandidaten-Item mit RelationshipId, CandidateType und Member-Identität.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Decision (Confirm, Decline oder Stop), Value (bestätigtes Präfix oder leer) und Attempts.

    .NOTES
    Strg+C (PipelineStoppedException) wird unverändert weitergereicht; bereits abgeschlossene Ergebnisse protokolliert
    der Orchestrator.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $relationshipId = [string] $Item.RelationshipId
    $stopResult = [pscustomobject]@{ Decision = 'Stop'; Value = ''; Attempts = 0 }

    if ($relationshipId.Length -lt 8) {
        return $stopResult
    }

    if ($null -eq $HostUi -and -not (Test-InteractiveHost)) {
        return $stopResult
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    $expectedPrefix = $relationshipId.Substring(0, 8)
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    foreach ($line in @(
            ''
            'BEENDIGUNG BESTÄTIGEN'
            '---------------------'
            ''
            'Member:'
            (Format-GovernanceMemberIdentity -Identity $Item)
            ''
            'Kandidat:'
            [string] $Item.CandidateType
            ''
            'Beziehung-ID:'
            $relationshipId
            ''
            'Zum Beenden die ersten 8 Zeichen der Beziehung-ID eingeben:'
            ''
            '[A] Kandidat ablehnen'
            '[S] Gesamten Bereinigungslauf anhalten'
            '[?] Hilfe'
            ''
        )) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    $attempts = 0

    while ($true) {
        Write-Log -Symbol Wait -Message 'Eingabe:'

        try {
            $rawAnswer = $ui.ReadLine()
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            throw
        }
        catch {
            Write-Log -Level WARN -Message (
                'Die Eingabe konnte nicht gelesen werden; der Bereinigungslauf wird angehalten: ' +
                (Protect-SensitiveText -Value $_.Exception.Message)
            )

            return [pscustomobject]@{ Decision = 'Stop'; Value = ''; Attempts = $attempts }
        }

        if ($null -eq $rawAnswer) {
            Write-Log -Level WARN -Message 'Es ist keine Eingabe verfügbar; der Bereinigungslauf wird angehalten.'

            return [pscustomobject]@{ Decision = 'Stop'; Value = ''; Attempts = $attempts }
        }

        $answer = ([string] $rawAnswer).Trim()

        if ($answer -eq '?') {
            foreach ($helpLine in @(
                    'Die ersten 8 Zeichen der angezeigten Beziehung-ID beenden genau diese Beziehung (Groß-/Kleinschreibung egal).'
                    '[A] lehnt nur diesen Kandidaten ab; die Beziehung bleibt aktiv.'
                    '[S] hält den gesamten Bereinigungslauf an; abgeschlossene Ergebnisse bleiben erhalten.'
                    'Enter, J oder andere Eingaben beenden nichts.'
                )) {
                Write-Log -Symbol Info -Message $helpLine
            }

            continue
        }

        $attempts++

        if ($answer.Equals('A', $comparison)) {
            return [pscustomobject]@{ Decision = 'Decline'; Value = ''; Attempts = $attempts }
        }

        if ($answer.Equals('S', $comparison)) {
            return [pscustomobject]@{ Decision = 'Stop'; Value = ''; Attempts = $attempts }
        }

        if ($answer.Length -eq 8 -and $answer.Equals($expectedPrefix, $comparison)) {
            return [pscustomobject]@{ Decision = 'Confirm'; Value = $expectedPrefix; Attempts = $attempts }
        }

        Write-Log -Level WARN -Message (
            'Die Eingabe stimmt nicht mit den ersten 8 Zeichen der Beziehung-ID überein. Bitte erneut eingeben oder ' +
            '[A], [S] beziehungsweise [?] wählen.'
        )
    }
}

function Read-GovernanceCleanupScope {
    <#
    .SYNOPSIS
    Liest den Umfang der sichtbaren Option [6]: alle Member mit Kandidaten oder genau einen Member mit Befund.

    .DESCRIPTION
    Diese reine Menüfunktion zeigt BEREINIGUNGSUMFANG und validiert die Auswahl lokal. Eine leere Eingabe wählt [1];
    H kehrt sicher zurück; ungültige Eingaben werden wiederholt. Beliebige FQDN-Eingaben gibt es nicht. Die Funktion ruft
    weder Engine noch Microsoft Graph auf.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. AllCleanupMembers, OneCleanupMember oder $null für H.

    .NOTES
    Die konkrete Eignung bestimmt anschließend das frische Option-[4]-Assessment.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    foreach ($line in @(
            ''
            'BEREINIGUNGSUMFANG'
            '------------------'
            ''
            '[1] Alle Member mit Bereinigungskandidaten'
            '[2] Einen bestimmten Member auswählen'
            '[H] Zurück zum Hauptmenü'
            ''
        )) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    while ($true) {
        $inputParameters = @{
            Prompt        = 'Auswahl eingeben'
            ParameterName = 'CleanupScope'
            DefaultValue  = '1'
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @inputParameters

        switch (([string] $selection).Trim().ToUpperInvariant()) {
            '1' { return 'AllCleanupMembers' }
            '2' { return 'OneCleanupMember' }
            'H' { return $null }
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Bereinigungsumfang auswählen.'
    }
}

function Read-GovernanceCleanupMemberSelection {
    <#
    .SYNOPSIS
    Wählt genau einen konfigurierten Member mit Bereinigungsbefund in Konfigurationsreihenfolge aus.

    .DESCRIPTION
    Diese Präsentationsfunktion der sichtbaren Option [6] zeigt ausschließlich Member mit mindestens einem Kandidaten,
    einem blockierten Element oder einem bereinigungsrelevanten Ausschluss als "[n] Name | FQDN | Orphan: x | Empty: y".
    Freie FQDN-Eingaben sind nicht möglich. H kehrt zurück, ungültige Eingaben werden wiederholt. Kein Graph-Aufruf.

    .PARAMETER MemberRow
    Member-Zeilen aus Get-GovernanceRelationshipCleanupPlanOverview mit CleanupRelevant = $true.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    Die ausgewählte Member-Zeile oder $null für H.

    .NOTES
    Blockierte Elemente werden nur angezeigt, wenn sie vorhanden sind.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $MemberRow,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $rows = @($MemberRow | Where-Object { $null -ne $_ })
    $heading = 'MEMBER MIT BEREINIGUNGSBEFUND AUSWÄHLEN'

    foreach ($line in @('', $heading, ('-' * $heading.Length), '')) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    for ($rowIndex = 0; $rowIndex -lt $rows.Count; $rowIndex++) {
        $row = $rows[$rowIndex]
        $rowText = "[$($rowIndex + 1)] $(Format-GovernanceMemberIdentity -Identity $row) | Orphan: $($row.Orphan) | Empty: $($row.Empty)"

        if ([int] $row.BlockedCount -gt 0) {
            $rowText += " | Blockiert: $($row.BlockedCount)"
        }

        Write-Log -Message $rowText -ConsoleLine @(New-ConsoleSegment -Text $rowText)
    }

    foreach ($line in @('', '[H] Zurück', '')) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-Log -Symbol Wait -Message 'Member auswählen:'
        $rawAnswer = $ui.ReadLine()
        $answer = if ($null -eq $rawAnswer) { 'H' } else { ([string] $rawAnswer).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }

        $position = 0

        if ([int]::TryParse($answer, [ref] $position) -and $position -ge 1 -and $position -le $rows.Count) {
            return $rows[$position - 1]
        }

        Write-Log -Level WARN -Message 'Bitte einen gültigen Member mit Bereinigungsbefund auswählen.'
    }
}

function Write-GovernanceRelationshipCleanupSummary {
    <#
    .SYNOPSIS
    Rendert BEREINIGUNGSERGEBNIS mit Member- und Kandidatenzählern sowie gruppierten Ergebniszeilen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion der sichtbaren Option [6] zählt ausschließlich über
    Get-GovernanceRelationshipCleanupOverview und zeigt danach die nicht leeren Abschnitte BEENDETE BEZIEHUNGEN,
    ABGELEHNTE KANDIDATEN, STATUS GEÄNDERT, BLOCKIERTE KANDIDATEN, UNVERIFIZIERTE BEENDIGUNGEN, FEHLGESCHLAGENE
    KANDIDATEN, NICHT VERSUCHTE KANDIDATEN und KANDIDATEN OHNE FREIGABE. Jede Zeile nennt Member-Name, FQDN,
    Kandidatentyp, Beziehungs-ID, Template-ID, Endergebnis und Grund. Kein Graph-Aufruf, keine Rohobjekte.

    .PARAMETER Result
    Member-Ergebnisse aus Invoke-GovernanceRelationshipCleanup.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Eine fehlende Beziehung oder ein nicht aktiver Status wird nie als verifizierte Beendigung dargestellt.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceRelationshipCleanupOverview -Result $Result
    $formatLine = {
        param(
            [string] $Label,

            [AllowNull()]
            [object] $Value,

            [int] $Width
        )

        $Label.PadRight([Math]::Max($Width, $Label.Length + 1)) + [string] $Value
    }

    Write-GovernanceCleanupHeading -Title 'BEREINIGUNGSERGEBNIS'
    Write-Log -Message ''

    foreach ($memberEntry in @(
            @{ Label = 'Verarbeitete Member:'; Value = $overview.ProcessedMembers }
            @{ Label = 'Member bereinigt:'; Value = $overview.CleanedMembers }
            @{ Label = 'Teilweise bereinigt:'; Value = $overview.PartiallyCleanedMembers }
            @{ Label = 'Ohne Kandidaten:'; Value = $overview.MembersWithoutCandidates }
            @{ Label = 'Abgelehnt:'; Value = $overview.DeclinedMembers }
            @{ Label = 'Blockiert:'; Value = $overview.BlockedMembers }
            @{ Label = 'Fehlgeschlagen:'; Value = $overview.FailedMembers }
        )) {
        Write-Log -Message (& $formatLine $memberEntry.Label $memberEntry.Value 22)
    }

    foreach ($optionalMemberEntry in @(
            @{ Label = 'Angehalten:'; Value = [int] $overview.StoppedMembers }
            @{ Label = 'Nur geplant (WhatIf):'; Value = [int] $overview.WhatIfMembers }
            @{ Label = 'Bestätigung nötig:'; Value = [int] $overview.ConfirmationRequiredMembers }
        )) {
        if ($optionalMemberEntry.Value -gt 0) {
            Write-Log -Message (& $formatLine $optionalMemberEntry.Label $optionalMemberEntry.Value 22)
        }
    }

    Write-Log -Message ''

    foreach ($candidateEntry in @(
            @{ Label = 'Kandidaten gefunden:'; Value = $overview.CandidatesFound }
            @{ Label = 'Orphan:'; Value = $overview.Orphan }
            @{ Label = 'Empty:'; Value = $overview.Empty }
            @{ Label = 'Bestätigt:'; Value = $overview.Confirmed }
            @{ Label = 'Abgelehnt:'; Value = $overview.Declined }
            @{ Label = 'Beendet:'; Value = $overview.Terminated }
            @{ Label = 'Verifiziert:'; Value = $overview.Verified }
            @{ Label = 'Status geändert:'; Value = $overview.StateChanged }
            @{ Label = 'Unverifiziert:'; Value = $overview.Unverified }
            @{ Label = 'Fehlgeschlagen:'; Value = $overview.Failed }
            @{ Label = 'Blockiert:'; Value = $overview.BlockedCandidates }
            @{ Label = 'Nicht versucht:'; Value = $overview.NotAttempted }
            @{ Label = 'Ausgeschlossen:'; Value = $overview.ExcludedItems }
        )) {
        Write-Log -Message (& $formatLine $candidateEntry.Label $candidateEntry.Value 22)
    }

    foreach ($optionalCandidateEntry in @(
            @{ Label = 'WhatIf:'; Value = [int] $overview.WhatIf }
            @{ Label = 'Bestätigung nötig:'; Value = [int] $overview.ConfirmationRequired }
        )) {
        if ($optionalCandidateEntry.Value -gt 0) {
            Write-Log -Message (& $formatLine $optionalCandidateEntry.Label $optionalCandidateEntry.Value 22)
        }
    }

    $candidates = @($overview.Candidates)
    $sections = @(
        [pscustomobject]@{ Title = 'BEENDETE BEZIEHUNGEN'; Items = @($candidates | Where-Object { [string] $_.Outcome -eq 'TerminatedVerified' }) }
        [pscustomobject]@{ Title = 'ABGELEHNTE KANDIDATEN'; Items = @($candidates | Where-Object { [string] $_.Outcome -eq 'SkippedByOperator' }) }
        [pscustomobject]@{ Title = 'STATUS GEÄNDERT'; Items = @($candidates | Where-Object { [string] $_.Outcome -eq 'SkippedStateChanged' }) }
        [pscustomobject]@{
            Title = 'BLOCKIERTE KANDIDATEN'
            Items = @(
                @($candidates | Where-Object { [string] $_.Outcome -eq 'Blocked' })
                @($overview.PlanBlocked)
            )
        }
        [pscustomobject]@{
            Title = 'UNVERIFIZIERTE BEENDIGUNGEN'
            Items = @($candidates | Where-Object { [string] $_.Outcome -in @('TerminationAcceptedUnverified', 'TerminationOutcomeUnknown') })
        }
        [pscustomobject]@{ Title = 'FEHLGESCHLAGENE KANDIDATEN'; Items = @($candidates | Where-Object { [string] $_.Outcome -eq 'TerminationFailed' }) }
        [pscustomobject]@{ Title = 'NICHT VERSUCHTE KANDIDATEN'; Items = @($candidates | Where-Object { [string] $_.Outcome -eq 'NotAttempted' }) }
        [pscustomobject]@{
            Title = 'KANDIDATEN OHNE FREIGABE'
            Items = @($candidates | Where-Object { [string] $_.Outcome -in @('WhatIf', 'ConfirmationRequired') })
        }
    )

    foreach ($section in $sections) {
        $sectionItems = @($section.Items | Where-Object { $null -ne $_ })

        if ($sectionItems.Count -eq 0) {
            continue
        }

        Write-GovernanceCleanupHeading -Title $section.Title

        foreach ($sectionItem in $sectionItems) {
            $typeText = if ($sectionItem.CandidateType) { [string] $sectionItem.CandidateType } else { [string] $sectionItem.RelationshipState }
            $outcomeText = if ([string] $sectionItem.Category -eq 'Candidate') { [string] $sectionItem.Outcome } else { 'Blocked (Plan)' }
            $reasonText = if ([string] $sectionItem.Category -eq 'Candidate') { [string] $sectionItem.OutcomeReason } else { [string] $sectionItem.EligibilityReason }
            Write-Log -Message ''
            Write-Log -Message (Format-GovernanceMemberIdentity -Identity $sectionItem)
            Write-Log -Indent 2 -Message (& $formatLine 'Typ:' $typeText 15)
            Write-Log -Indent 2 -Message (& $formatLine 'Beziehung-ID:' $sectionItem.RelationshipId 15)
            Write-Log -Indent 2 -Message (& $formatLine 'Template-ID:' $sectionItem.PolicyTemplateId 15)
            Write-Log -Indent 2 -Message (& $formatLine 'Ergebnis:' $outcomeText 15)
            Write-Log -Indent 2 -Message (& $formatLine 'Grund:' $reasonText 15)

            if (-not [string]::IsNullOrWhiteSpace([string] $sectionItem.PatchClientRequestId)) {
                $correlationText = "client-request-id $($sectionItem.PatchClientRequestId)"

                if (-not [string]::IsNullOrWhiteSpace([string] $sectionItem.PatchRequestId)) {
                    $correlationText += ", request-id $($sectionItem.PatchRequestId)"
                }

                Write-Log -Indent 2 -Message (& $formatLine 'Korrelation:' $correlationText 15)
            }
        }
    }
}
