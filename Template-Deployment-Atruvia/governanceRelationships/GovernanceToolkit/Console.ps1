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

# Darstellungszustand der kompakten Konsole: letzte Zeilenart (Text, Blank oder Underline), optionale feste Breite
# für Tests (0 = automatisch) und Rückfallbreite, falls der Host keine Fensterbreite liefert.
$script:ConsoleLastLineKind = 'Text'
$script:ConsoleWidthOverride = 0
$script:ConsoleFallbackWidth = 120
$script:ConsoleUnicodeHosts = @('ConsoleHost', 'Visual Studio Code Host')
$script:ConsoleDot = [string] [char] 0x00B7

# Interaktive Ausgabedetails-Ansicht: Während der Detailansicht erscheinen fachliche Detailzeilen (-OperationalDetail)
# auf der Konsole, ohne dass -Diagnostic gesetzt sein muss. Die technische Ausführungsspur bleibt davon unberührt.
$script:OperationalDetailOutput = $false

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
    Kennzeichnet eine technische Ausführungszeile, die auf der Konsole nur mit -Diagnostic angezeigt wird, aber stets im
    Log steht. Sie beschreibt Authentifizierung, Tokenprüfung, PIM, Graph-Aufrufe, Phasen und technische Fehler.

    .PARAMETER OperationalDetail
    Kennzeichnet eine fachliche Detailzeile (etwa vollständige Template-Zuweisungen, Beziehungsmetadaten oder
    Request-Historie). Sie steht stets im Log und erscheint auf der Konsole nur während der interaktiven
    Ausgabedetails-Ansicht; -Diagnostic zeigt sie nicht.

    .PARAMETER ConsoleLine
    Vorab erzeugte Konsolensegmente (New-ConsoleSegment) für Banner, Rahmen, Tabellen oder das Operator-Menü.

    .PARAMETER Wrap
    Bricht eine zu lange Konsolenzeile an Wortgrenzen mit hängender Einrückung um. IDs, FQDNs und andere
    zusammenhängende Wörter werden nie getrennt oder gekürzt. Die Logdatei erhält stets die vollständige Zeile.

    .PARAMETER WrapIndent
    Zusätzliche Einrückung der Folgezeilen eines umgebrochenen Textes gegenüber der ersten Zeile (Standard: 2).

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich auf den Host-Informationsstrom und optional in die Logdatei.

    .NOTES
    Steuert keine Fachlogik; Aufrufer dürfen Rückgabewerte niemals von Konsolenausgaben abhängig machen. Auf der Konsole
    erscheinen nie zwei Leerzeilen hintereinander und keine Leerzeile direkt unter einer Überschriftenlinie; die Logdatei
    behält jede Zeile unverändert.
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

        [switch] $OperationalDetail,

        [object[]] $ConsoleLine,

        [switch] $Wrap,

        [ValidateRange(0, 20)]
        [int] $WrapIndent = 2
    )

    # Protokollstufe aus dem gewählten Statussymbol ableiten, sofern der Aufrufer kein explizites Level übergab.
    if (-not $PSBoundParameters.ContainsKey('Level') -and $PSBoundParameters.ContainsKey('Symbol')) {
        $Level = [string] $script:StatusSymbols[$Symbol].Level
    }

    # Meldung vor jeder Konsolen- oder Dateiausgabe von Tokenmustern bereinigen.
    $safeMessage = Protect-SensitiveText -Value $Message
    $timestamp = [DateTime]::UtcNow.ToString('o')
    $line = "[$timestamp] [$Level] $safeMessage"

    # Auf der Konsole ausgeben, sofern keine unterdrückte Detailzeile vorliegt. Technische Detailzeilen (-Detail)
    # erscheinen nur mit -Diagnostic; fachliche Detailzeilen (-OperationalDetail) erscheinen ausschließlich während
    # der interaktiven Ausgabedetails-Ansicht.
    if ((-not $OperationalDetail -or $script:OperationalDetailOutput) -and (-not $Detail -or $script:DiagnosticOutput)) {
        $style = Get-ConsoleStyle
        $lineKind = Get-ConsoleLineKind -Text $safeMessage

        # Leerzeilen-Richtlinie nur für die Konsole: keine Doppel-Leerzeile und keine Leerzeile unter einer Überschrift.
        $suppressConsoleLine = ($lineKind -eq 'Blank') -and ($script:ConsoleLastLineKind -ne 'Text')

        if (-not $suppressConsoleLine) {
            $script:ConsoleLastLineKind = $lineKind
            $lineSegments = [System.Collections.Generic.List[object]]::new()

            if ($PSBoundParameters.ContainsKey('ConsoleLine')) {
                $lineSegments.Add(@($ConsoleLine))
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
                $textLines = @($safeMessage)
                $continuationPadding = ''

                # Lange Zeilen an Wortgrenzen umbrechen; Folgezeilen behalten die Breite von Symbolspalte und Zähler.
                if ($Wrap) {
                    $prefixWidth = Get-ConsolePrefixWidth -Indent $lineIndent -Counter $Counter
                    $textLines = @(Split-ConsoleText -Text $safeMessage -Width ((Get-ConsoleWidth) - $prefixWidth) -ContinuationIndent $WrapIndent)
                    $continuationPadding = ' ' * $(if ($Counter) { $Counter.Length + 3 } else { 0 })
                }

                for ($textIndex = 0; $textIndex -lt $textLines.Count; $textIndex++) {
                    $lineParameters = @{
                        Text    = if ($textIndex -eq 0) { $textLines[$textIndex] } else { $continuationPadding + $textLines[$textIndex] }
                        Style   = $style
                        Symbol  = if ($textIndex -eq 0) { $symbolName } else { '' }
                        Level   = $Level
                        Indent  = $lineIndent
                        Counter = if ($textIndex -eq 0) { $Counter } else { '' }
                    }
                    $lineSegments.Add(@(Get-ConsoleLine @lineParameters -Highlight:$Highlight -Dim:$Detail))
                }
            }

            foreach ($segments in $lineSegments) {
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

function Write-GovernanceTrace {
    <#
    .SYNOPSIS
    Schreibt eine technische Ausführungszeile mit festem Präfix für den Diagnosemodus.

    .DESCRIPTION
    Diese reine Darstellungsfunktion bündelt die technische Ausführungsspur des Toolkits. Sie ergänzt die Meldung um
    ein einheitliches Präfix (AUTH, TOKEN, PIM, GRAPH, PHASE, VERIFY oder ERROR) und schreibt sie als Detailzeile über
    Write-Log. Auf der Konsole erscheint die Zeile ausschließlich mit -Diagnostic; die Logdatei erhält sie immer. Sie
    bereinigt den Text über Protect-SensitiveText, ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Category
    Die technische Kategorie: AUTH, TOKEN, PIM, GRAPH, PHASE, VERIFY oder ERROR.

    .PARAMETER Message
    Der technische Meldungstext ohne Präfix.

    .PARAMETER Level
    Optionale Protokollstufe (INFO, WARN oder ERROR) für die Logdatei.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Tokens, Authorization-Header und vertrauliche Antwortkörper dürfen nie übergeben werden; Write-Log maskiert
    zusätzlich alle bekannten Geheimnismuster.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('AUTH', 'TOKEN', 'PIM', 'GRAPH', 'PHASE', 'VERIFY', 'ERROR')]
        [string] $Category,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO'
    )

    Write-Log -Detail -Level $Level -Wrap -Message "[$Category] $Message"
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

function Get-ConsoleWidth {
    <#
    .SYNOPSIS
    Liefert die nutzbare Zeilenbreite der Konsole für das Umbrechen und Packen langer Ausgaben.

    .DESCRIPTION
    Diese reine Hilfsfunktion bestimmt die Breite in Spalten in folgender Reihenfolge: ausdrücklicher Wert aus
    $script:ConsoleWidthOverride (feste Anzeigebreite und Offline-Tests), Umgebungsvariable GOVERNANCE_CONSOLE_WIDTH,
    erkannte Fensterbreite des Hosts und zuletzt der Rückfallwert aus $script:ConsoleFallbackWidth (120). Bei umgeleiteter
    Ausgabe ist die Fensterbreite nicht lesbar; dann gilt der Rückfallwert. Das Ergebnis wird auf 60 bis 1000 Spalten
    begrenzt. Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .OUTPUTS
    System.Int32. Die Zeilenbreite in Spalten.

    .NOTES
    Die Breite steuert ausschließlich Umbruch und Zählerpackung der Konsolenanzeige; Logdatei und Ergebnisobjekte bleiben
    unverändert.
    #>
    param()

    $width = [int] $script:ConsoleWidthOverride

    if ($width -le 0) {
        $parsedWidth = 0

        if ([int]::TryParse([string] $env:GOVERNANCE_CONSOLE_WIDTH, [ref] $parsedWidth)) {
            $width = $parsedWidth
        }
    }

    if ($width -le 0) {
        try { $width = [int] $Host.UI.RawUI.WindowSize.Width } catch { $width = 0 }
    }

    if ($width -le 0) {
        $width = [int] $script:ConsoleFallbackWidth
    }

    return [Math]::Min(1000, [Math]::Max(60, $width))
}

function Get-ConsolePrefixWidth {
    <#
    .SYNOPSIS
    Berechnet die Breite, die Einrückung, Symbolspalte und Zähler vor dem Meldungstext einer Konsolenzeile belegen.

    .DESCRIPTION
    Diese reine Hilfsfunktion spiegelt den Aufbau von Get-ConsoleLine wider (2 Zeichen plus 2 je Einrückungsstufe,
    Symbolspalte von 1 Zeichen im Unicode- oder 8 Zeichen im ASCII-Modus, ein Leerzeichen und optional der Zähler). Sie
    ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Indent
    Einrückungsstufe der Zeile (0 bis 4).

    .PARAMETER Counter
    Optionaler Schrittzähler vor dem Meldungstext.

    .OUTPUTS
    System.Int32. Die Anzahl der Spalten vor dem Meldungstext.

    .NOTES
    Dient nur der Berechnung des verfügbaren Platzes für Umbruch und Zählerpackung.
    #>
    param(
        [ValidateRange(0, 4)]
        [int] $Indent = 0,

        [string] $Counter = ''
    )

    $cellWidth = if ((Get-ConsoleStyle).Unicode) { 1 } else { 8 }
    $counterWidth = if ($Counter) { $Counter.Length + 3 } else { 0 }

    return 2 + (2 * $Indent) + $cellWidth + 1 + $counterWidth
}

function Get-ConsoleLineKind {
    <#
    .SYNOPSIS
    Ordnet eine Konsolenzeile der Art Blank (leer), Underline (Überschriftenlinie) oder Text zu.

    .DESCRIPTION
    Diese reine Hilfsfunktion liefert die Grundlage der Leerzeilen-Richtlinie von Write-Log. Eine Zeile aus nur
    Leerzeichen ist Blank, eine Zeile aus mindestens drei Bindestrichen, Gleichheitszeichen oder entsprechenden
    Rahmenzeichen ist Underline, alles andere ist Text. Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Text
    Der bereits bereinigte Meldungstext der Zeile.

    .OUTPUTS
    System.String. Blank, Underline oder Text.

    .NOTES
    Wird nur für die Konsolenanzeige ausgewertet; die Logdatei bleibt unverändert.
    #>
    param(
        [AllowEmptyString()]
        [string] $Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return 'Blank'
    }

    if ($Text -match '^\s*(?:-{3,}|={3,}|\u2500{3,}|\u2550{3,})\s*$') {
        return 'Underline'
    }

    return 'Text'
}

function Split-ConsoleText {
    <#
    .SYNOPSIS
    Bricht einen Text an Wortgrenzen auf eine Zielbreite um, ohne zusammenhängende Wörter zu trennen oder zu kürzen.

    .DESCRIPTION
    Diese reine Hilfsfunktion erhält die führende Einrückung der ersten Zeile, rückt Folgezeilen um ContinuationIndent
    weiter ein und trennt nie innerhalb eines Wortes. GUIDs, FQDNs, Request-IDs und lange Fehlermeldungswörter bleiben
    daher vollständig und dürfen die Zielbreite überschreiten. Ein alleinstehender senkrechter Strich bleibt am
    vorangehenden Wort, sodass keine Folgezeile mit einem Trennstrich beginnt. Innere Mehrfach-Leerzeichen bleiben in
    unveränderten Zeilen erhalten. Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Text
    Der einzeilige Text, der umgebrochen werden soll.

    .PARAMETER Width
    Die maximale Zeilenbreite in Zeichen für den Text ohne Symbolspalte.

    .PARAMETER ContinuationIndent
    Zusätzliche Einrückung der Folgezeilen gegenüber der ersten Zeile.

    .OUTPUTS
    System.String[]. Die umgebrochenen Zeilen; ein ausreichend kurzer Text kommt unverändert als eine Zeile zurück.

    .NOTES
    Eine Breite kleiner als 1 schaltet den Umbruch ab.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,

        [Parameter(Mandatory)]
        [int] $Width,

        [ValidateRange(0, 20)]
        [int] $ContinuationIndent = 2
    )

    if ($Width -lt 1 -or $Text.Length -le $Width) {
        return @($Text)
    }

    $lead = [regex]::Match($Text, '^\s*').Value
    $body = $Text.Substring($lead.Length)
    $continuation = ' ' * ($lead.Length + $ContinuationIndent)
    $units = [System.Collections.Generic.List[string]]::new()
    $separators = [System.Collections.Generic.List[string]]::new()

    # Wörter und die jeweils folgenden Leerzeichen trennen; ein alleinstehendes | haftet am vorangehenden Wort.
    foreach ($match in [regex]::Matches($body, '\S+|\s+')) {
        $token = [string] $match.Value

        if ([string]::IsNullOrWhiteSpace($token)) {
            if ($separators.Count -gt 0) {
                $separators[$separators.Count - 1] = $separators[$separators.Count - 1] + $token
            }

            continue
        }

        if ($token -eq '|' -and $units.Count -gt 0) {
            $last = $units.Count - 1
            $units[$last] = $units[$last] + $separators[$last] + $token
            $separators[$last] = ''
            continue
        }

        $units.Add($token)
        $separators.Add('')
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $current = $lead
    $hasWord = $false

    for ($index = 0; $index -lt $units.Count; $index++) {
        if ($hasWord -and ($current + $units[$index]).Length -gt $Width) {
            $lines.Add($current.TrimEnd())
            $current = $continuation
        }

        $current += $units[$index] + $separators[$index]
        $hasWord = $true
    }

    $lines.Add($current.TrimEnd())

    return $lines.ToArray()
}

function Format-GovernanceCounterLine {
    <#
    .SYNOPSIS
    Packt kurze Zähler der Form Bezeichnung: Wert zu wenigen Konsolenzeilen, getrennt durch einen senkrechten Strich.

    .DESCRIPTION
    Diese reine Formatierungsfunktion ersetzt untereinander stehende Zähler durch Zeilen wie
    Current: 3 | Missing: 0 | Stale: 0. Je Zeile stehen höchstens drei Zähler, ab 100 Spalten Konsolenbreite höchstens
    vier, und eine Zeile überschreitet die verfügbare Breite nie, es sei denn ein einzelner Zähler ist selbst länger.
    Bezeichnungen, Werte und Reihenfolge bleiben unverändert; es wird nichts berechnet. Sie ruft Microsoft Graph nicht
    auf und verändert keinen Zustand.

    .PARAMETER Item
    Die fertig formatierten Zähler, etwa Current: 3. Leere Einträge werden übersprungen.

    .PARAMETER MaxPerLine
    Optionale Höchstzahl je Zeile (1 bis 8); 0 bedeutet drei Zähler unter 100 Spalten und vier ab 100 Spalten.

    .PARAMETER Indent
    Einrückungsstufe der späteren Konsolenzeilen zur Berechnung des verfügbaren Platzes.

    .PARAMETER Flat
    Rechnet mit Zeilen ohne Einrückung und Symbolspalte (Menü, Kopf und Abschlussblock) statt mit Standardzeilen.

    .OUTPUTS
    System.String[]. Die gepackten Zeilen in ursprünglicher Reihenfolge.

    .NOTES
    Zählerberechnungen bleiben bei den Aufrufern; diese Funktion formatiert nur vorhandene Texte.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Item,

        [ValidateRange(0, 8)]
        [int] $MaxPerLine = 0,

        [ValidateRange(0, 4)]
        [int] $Indent = 0,

        [switch] $Flat
    )

    $width = Get-ConsoleWidth

    if ($MaxPerLine -le 0) {
        $MaxPerLine = if ($width -ge 100) { 4 } else { 3 }
    }

    $available = if ($Flat) { $width } else { $width - (Get-ConsolePrefixWidth -Indent $Indent) }
    $lines = [System.Collections.Generic.List[string]]::new()
    $current = ''
    $count = 0

    foreach ($entry in @($Item | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        if ($count -eq 0) {
            $current = $entry
            $count = 1
            continue
        }

        $candidate = "$current | $entry"

        if ($count -ge $MaxPerLine -or $candidate.Length -gt $available) {
            $lines.Add($current)
            $current = $entry
            $count = 1
        }
        else {
            $current = $candidate
            $count++
        }
    }

    if ($count -gt 0) {
        $lines.Add($current)
    }

    return $lines.ToArray()
}

function Write-GovernanceCounterLine {
    <#
    .SYNOPSIS
    Schreibt gepackte Zählerzeilen über Write-Log, jeweils mit senkrechtem Strich zwischen den Zählern.

    .DESCRIPTION
    Diese Darstellungsfunktion formatiert die übergebenen Zähler mit Format-GovernanceCounterLine und gibt jede Zeile mit
    der gewünschten Einrückung aus. Überlange einzelne Zähler werden an Wortgrenzen umgebrochen. Sie ruft Microsoft Graph
    nicht auf, berechnet keine Zähler und verändert keine Fachobjekte.

    .PARAMETER Item
    Die fertig formatierten Zähler, etwa Orphan: 1.

    .PARAMETER MaxPerLine
    Optionale Höchstzahl je Zeile; 0 wählt die Anzahl nach der Konsolenbreite.

    .PARAMETER Indent
    Optionale Einrückungsstufe (0 bis 4); ohne Angabe gilt die aktuelle Abschnittseinrückung.

    .PARAMETER Flat
    Schreibt die Zeilen ohne Einrückung und Symbolspalte wie Menü- und Abschlusszeilen (Write-GovernanceMenuLine).

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Dient dazu, vertikale Zählerlisten ohne Informationsverlust zu verdichten.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $Item,

        [ValidateRange(0, 8)]
        [int] $MaxPerLine = 0,

        [ValidateRange(0, 4)]
        [int] $Indent,

        [switch] $Flat
    )

    if ($Flat) {
        foreach ($line in @(Format-GovernanceCounterLine -Item $Item -MaxPerLine $MaxPerLine -Flat)) {
            Write-GovernanceMenuLine -Text $line
        }

        return
    }

    $lineIndent = if ($PSBoundParameters.ContainsKey('Indent')) { $Indent } else { $script:ConsoleIndent }

    foreach ($line in @(Format-GovernanceCounterLine -Item $Item -MaxPerLine $MaxPerLine -Indent $lineIndent)) {
        Write-Log -Indent $lineIndent -Wrap -Message $line
    }
}

function Write-GovernanceMenuLine {
    <#
    .SYNOPSIS
    Schreibt eine Menü-, Kopf- oder Abschlusszeile ohne Einrückung und Symbolspalte, optional mit Umbruch.

    .DESCRIPTION
    Diese Darstellungsfunktion kapselt das Schreiben einer farbigen Konsolenzeile über Write-Log und New-ConsoleSegment.
    Mit -Wrap werden zu lange Zeilen an Wortgrenzen auf die Konsolenbreite umgebrochen; zusammenhängende Wörter wie IDs
    und FQDNs bleiben vollständig. Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Text
    Der Zeilentext; er darf leer sein und erzeugt dann eine Leerzeile.

    .PARAMETER Color
    Optionaler Name der Konsolen-Vordergrundfarbe.

    .PARAMETER Wrap
    Bricht eine zu lange Zeile an Wortgrenzen mit zwei Zeichen hängender Einrückung um.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Logdatei erhält jede umgebrochene Zeile einzeln; fachliche Inhalte werden nie gekürzt.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,

        [string] $Color = '',

        [switch] $Wrap
    )

    $lines = if ($Wrap) { @(Split-ConsoleText -Text $Text -Width (Get-ConsoleWidth)) } else { @($Text) }

    foreach ($line in $lines) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line -Color $Color)
    }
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
        "[TOKEN] Rollen-IDs im Token (Claim wids) von '$($Session.Account)' in '$($Session.TenantFqdn)': $widsText. " +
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
    Write-Log -Wrap -Message 'GESAMTÜBERSICHT'
    Write-Log -Wrap -Message '---------------'
    Write-GovernanceCounterLine -Item @(
        "Verarbeitete Member: $($overview.ProcessedMembers)"
        "Erfolgreich geprüft: $($overview.SuccessfulMembers)"
        "Fehlgeschlagene Member: $($overview.FailedMembers)"
        "Member mit Handlungsbedarf: $($overview.ActionableMembers)"
        "Member ohne Handlungsbedarf: $($overview.NoActionMembers)"
    )
    Write-GovernanceCounterLine -Item @(
        "Current: $($overview.Current)"
        "Missing: $($overview.Missing)"
        "Stale: $($overview.Stale)"
        "PendingRequest: $($overview.PendingRequest)"
        "Orphan: $($overview.Orphan)"
        "Empty: $($overview.Empty)"
        "OtherGroup: $($overview.OtherGroup)"
    )

    # Fehlgeschlagene Member getrennt aufführen; die vollständige Ausnahme bleibt im vorhandenen Diagnosepfad.
    if (@($overview.FailedMember).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'FEHLGESCHLAGENE MEMBER'
        Write-Log -Wrap -Message '----------------------'

        foreach ($failure in @($overview.FailedMember)) {
            Write-Log -Wrap -Message "$($failure.Member) | $(Protect-SensitiveText -Value $failure.Message)"
        }
    }

    Write-Log -Message ''
    Write-Log -Wrap -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Wrap -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        $memberText = [string] $row.Member

        if ([string]::IsNullOrWhiteSpace($memberText)) {
            $memberText = [string] $row.MemberTenantId
        }

        Write-Log -Wrap -WrapIndent 4 -Message (
            "$memberText | Current $($row.Current) | Missing $($row.Missing) | Stale $($row.Stale) | " +
            "Pending $($row.PendingRequest) | Orphan $($row.Orphan) | Empty $($row.Empty) | Fehler $($row.ErrorCount)"
        )
    }

    # Empfehlungen ausschließlich aus den strukturierten Klassifikationen ableiten, ohne eine weitere Operation zu starten.
    Write-Log -Message ''
    Write-Log -Wrap -Message 'NÄCHSTE SCHRITTE'
    Write-Log -Wrap -Message '----------------'
    $requestWork = [int] $overview.Missing + [int] $overview.Stale
    $candidateWork = [int] $overview.Orphan + [int] $overview.Empty

    if ($requestWork -gt 0) {
        Write-Log -Wrap -Message "$($overview.Missing) fehlende und $($overview.Stale) veraltete Beziehungen wurden gefunden."
        Write-Log -Wrap -Message "Historische Direktaktion -Action 6 verwenden, um $requestWork Governance-Requests anzulegen."
    }

    if ([int] $overview.PendingRequest -gt 0) {
        Write-Log -Wrap -Message "$($overview.PendingRequest) ausstehende Governance-Requests wurden gefunden."
        Write-Log -Wrap -Message 'Historische Direktaktion -Action 7 verwenden, um diese Requests anzunehmen und zu überprüfen.'
    }

    if ($candidateWork -gt 0) {
        Write-Log -Wrap -Message "$candidateWork verwaiste oder leere Beziehungen wurden gefunden."
        Write-Log -Wrap -Message 'Option [6] Remove-GovernanceRelationshipCandidate verwenden, um die Beendigungskandidaten zu prüfen.'
    }

    if ($requestWork -eq 0 -and [int] $overview.PendingRequest -eq 0 -and $candidateWork -eq 0 -and [int] $overview.FailedMembers -eq 0) {
        Write-Log -Wrap -Message 'Es ist keine Aktion erforderlich.'
    }

    if ([int] $overview.FailedMembers -gt 0) {
        Write-Log -Wrap -Message (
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

function Get-GovernanceUntrackedTenantPresentation {
    <#
    .SYNOPSIS
    Liest den operationellen UntrackedTenant-Befund genau einmal aus dem autoritativen Ergebnisdatensatz.

    .DESCRIPTION
    Diese reine Lesehilfe der Option [4] entnimmt den Befund ausschließlich dem Ergebnis, das ihn als autoritativer
    Eigentümer führt (UntrackedTenantOwner = $true). Die Sammlung kann von mehreren Member-Ergebnissen referenziert
    werden; ein Summieren über alle Ergebnisse würde denselben Tenant mehrfach zählen. Deshalb wird hier genau ein
    Datensatz gelesen und unverändert weitergereicht. Fehlt ein Eigentümer, ist der Befund nicht verfügbar und es wird
    keine Aussage erfunden. Die Funktion ruft Microsoft Graph nicht auf und verändert kein Ergebnisobjekt.

    .PARAMETER Result
    Erweiterte Vergleichsergebnisse aus Invoke-GovernanceMaintenanceAssessment.

    .OUTPUTS
    PSCustomObject mit Available, ClassificationState, UntrackedTenants, UntrackedTenantCount,
    UntrackedRelationshipCount, Suppressed, Reason, Diagnostics und TemplateInventoryComplete.

    .NOTES
    ClassificationState ist Verified, Empty oder Suppressed. Nur Verified und Empty beruhen auf vollständigen
    Inventaren; Suppressed ist ausdrücklich keine Aussage über die Abwesenheit unkonfigurierter Tenants.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $owner = $null

    foreach ($item in @($Result | Where-Object { $null -ne $_ })) {
        if ([bool] (Get-SafeProperty -InputObject $item -Name 'UntrackedTenantOwner' -Default $false)) {
            $owner = $item
            break
        }
    }

    if ($null -eq $owner) {
        return [pscustomobject]@{
            Available                  = $false
            ClassificationState        = ''
            UntrackedTenants           = [object[]] @()
            UntrackedTenantCount       = 0
            UntrackedRelationshipCount = 0
            Suppressed                 = $false
            Reason                     = ''
            Diagnostics                = [string[]] @()
            TemplateInventoryComplete  = $true
        }
    }

    return [pscustomobject]@{
        Available                  = $true
        ClassificationState        = [string] (
            Get-SafeProperty -InputObject $owner -Name 'UntrackedTenantClassificationState'
        )
        UntrackedTenants           = [object[]] @(Get-SafeArray -InputObject $owner -Name 'UntrackedTenants')
        UntrackedTenantCount       = [int] (
            Get-SafeProperty -InputObject $owner -Name 'UntrackedTenantCount' -Default 0
        )
        UntrackedRelationshipCount = [int] (
            Get-SafeProperty -InputObject $owner -Name 'UntrackedRelationshipCount' -Default 0
        )
        Suppressed                 = [bool] (
            Get-SafeProperty -InputObject $owner -Name 'UntrackedTenantSuppressed' -Default $false
        )
        Reason                     = [string] (Get-SafeProperty -InputObject $owner -Name 'UntrackedTenantReason')
        Diagnostics                = [string[]] @(
            Get-SafeArray -InputObject $owner -Name 'UntrackedTenantDiagnostics'
        )
        TemplateInventoryComplete   = [bool] (
            Get-SafeProperty -InputObject $owner -Name 'TemplateInventoryComplete' -Default $true
        )
    }
}

function Format-GovernanceUntrackedTenantIdentity {
    <#
    .SYNOPSIS
    Formatiert die Identität eines nicht konfigurierten Tenants ohne doppelten Namen und ohne erfundene Angabe.

    .DESCRIPTION
    Diese reine Präsentationshilfe trennt den von Graph gelieferten Tenant-Anzeigenamen von der kanonischen Tenant-ID.
    Ein vorhandener Name, der sich von der Tenant-ID unterscheidet, erscheint als "Name | Tenant-ID"; fehlt der Name
    oder entspricht er der Tenant-ID, erscheint die Tenant-ID genau einmal. Liegt keine Tenant-ID vor, bleibt der Name
    die Identität. Die Funktion leitet keinen Namen aus FQDNs, Template-Namen oder Gruppenpräfixen ab und ruft
    Microsoft Graph nicht auf.

    .PARAMETER Tenant
    Tenant-Eintrag aus dem autoritativen UntrackedTenant-Befund.

    .OUTPUTS
    System.String. Sichere kompakte Darstellung einer einzelnen Tenant-Identität.

    .NOTES
    Ein Template-Name ist niemals ein Tenant-Name; die Tenant-ID bleibt die belastbare Identität.
    #>
    param(
        [AllowNull()]
        [object] $Tenant
    )

    $tenantName = ([string] (Get-SafeProperty -InputObject $Tenant -Name 'TenantName')).Trim()
    $tenantId = ([string] (Get-SafeProperty -InputObject $Tenant -Name 'TenantId')).Trim()

    if ([string]::IsNullOrWhiteSpace($tenantId)) {
        if ([string]::IsNullOrWhiteSpace($tenantName)) {
            return 'Unbekannter Tenant'
        }

        return $tenantName
    }

    if (
        [string]::IsNullOrWhiteSpace($tenantName) -or
        [string]::Equals($tenantName, $tenantId, [System.StringComparison]::OrdinalIgnoreCase)
    ) {
        return $tenantId
    }

    return "$tenantName | $tenantId"
}

function Format-GovernanceUntrackedRelationshipLine {
    <#
    .SYNOPSIS
    Formatiert eine Beziehung eines nicht konfigurierten Tenants als kompakte Zeile mit unabhängiger Template-Einstufung.

    .DESCRIPTION
    Diese reine Präsentationshilfe erzeugt die Zeile "Template | vVersion | Status | Einstufung". Der Template-Name
    stammt ausschließlich aus dem bereits klassifizierten Beziehungsbefund; fehlt er, bleibt die vorhandene
    Policy-Template-ID die Identität und es wird kein Name erfunden. Die Einstufung stammt unverändert aus der
    gemeinsamen Template-Statusabbildung und damit aus TemplateManagementState und TemplateExists, nie aus dem
    Namenspräfix. Die Funktion ruft Microsoft Graph nicht auf und verändert den Befund nicht.

    .PARAMETER Relationship
    Beziehungseintrag aus dem autoritativen UntrackedTenant-Befund.

    .PARAMETER TemplateInventoryComplete
    Kennzeichnet, ob das Template-Inventar vollständig gelesen wurde; ein fehlendes Template ist nur dann belastbar.

    .OUTPUTS
    PSCustomObject mit Line (kompakte Beziehungszeile) und Reason (Hinweisgrund oder leer). Reason ist nur für
    erklärungsbedürftige Zustände gefüllt: fehlendes Template, fehlerhafte Daten, unbekannte Daten oder nicht
    verfügbarer Template-Status.

    .NOTES
    Ein nicht konfigurierter Tenant macht seine Beziehungen nicht zu Orphan-Befunden; die Einstufung bleibt unabhängig.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship,

        [bool] $TemplateInventoryComplete = $true
    )

    $templateName = ([string] (
        Get-SafeProperty -InputObject $Relationship -Name 'PolicyTemplateDisplayName'
    )).Trim()
    $templateId = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'PolicyTemplateId')).Trim()

    if ([string]::IsNullOrWhiteSpace($templateName)) {
        $templateName = if ([string]::IsNullOrWhiteSpace($templateId)) { 'Template unbekannt' } else { $templateId }
    }

    $versionValue = Get-SafeProperty -InputObject $Relationship -Name 'PolicyTemplateVersion'
    $versionText = if ($null -eq $versionValue -or [string]::IsNullOrWhiteSpace([string] $versionValue)) {
        'Version unbekannt'
    }
    else {
        "v$versionValue"
    }

    $status = ([string] (Get-SafeProperty -InputObject $Relationship -Name 'Status')).Trim()
    $statusText = if ([string]::IsNullOrWhiteSpace($status)) { 'Status unbekannt' } else { $status }
    $templateStatus = Get-GovernanceRelationshipTemplateStatus -Item $Relationship -TemplateInventoryComplete $TemplateInventoryComplete
    $templateExists = [bool] (Get-SafeProperty -InputObject $Relationship -Name 'TemplateExists' -Default $false)

    # Ein Hinweisgrund erscheint in der normalen Ansicht nur für tatsächlich erklärungsbedürftige Zustände: fehlendes
    # Template, fehlerhafte Daten oder unbekannte Daten. Die reguläre Einstufung Untracked trägt ihre Aussage bereits im
    # Label und würde als zusätzliche Zeile nur wiederholen. Der Grund wird für diese Ansicht eigenständig formuliert,
    # weil der Text der Option [3] auf eine Prüfung in Option [4] verweist und hier nur wiederholen würde.
    $reasonText = ''

    if (-not $templateExists) {
        $reasonText = if ($TemplateInventoryComplete) {
            "Template nicht im vollständigen Master-Template-Inventar | Template-ID: $templateId"
        }
        else {
            "Template-Inventar unvollständig, ein fehlendes Template ist nicht belastbar | Template-ID: $templateId"
        }
    }
    elseif ($templateStatus.Label -in @('Malformed', 'Unknown', 'Nicht verfügbar')) {
        $reasonText = [string] $templateStatus.Reason
    }

    return [pscustomobject]@{
        Line   = "$templateName | $versionText | $statusText | $($templateStatus.Label)"
        Reason = $reasonText
    }
}

function Write-GovernanceMaintenanceAssessmentSummary {
    <#
    .SYNOPSIS
    Rendert den finalen read-only Vergleich als kompakten Befundbericht mit Handlungsbedarf und Ausnahmebefunden.

    .DESCRIPTION
    Diese reine Präsentationsfunktion gehört ausschließlich zur sichtbaren Option [4]. Sie trennt konfigurierte Member
    und nicht konfigurierte Tenants in zwei Abschnitte. Der Abschnitt KONFIGURIERTE MEMBER zeigt je geprüftem Member
    genau eine Identitätszeile mit den Pflichtzählern Current, Missing und Stale und trennt danach Handlungsbedarf,
    Ausnahmebefunde, Onboarding-Grenzen und fehlgeschlagene Member. Stale erscheint als Aktualisierung mit
    Versionsübergang, Missing als rein informatives Bereitstellungsangebot ohne Auswahl und ohne Ausführung. Orphan,
    Empty, OtherGroup, PendingRequest, Duplikate, unklarer Requeststatus und nicht verfügbare Daten bleiben mit stabilen
    IDs und strukturierten Gründen sichtbar. Nullzähler erscheinen nicht. Der Abschnitt NICHT KONFIGURIERTE TENANTS
    erscheint ausschließlich bei belegtem Befund und zeigt je kanonischer Tenant-ID genau einen Block mit seinen aktiven
    Beziehungen und deren unabhängiger Template-Einstufung. Eine unterdrückte Prüfung erscheint als Hinweis mit dem
    tatsächlichen Grund und nie als belegter Leerbefund. Die Funktion ruft keinen Graph-Endpunkt auf, verändert keine
    Ergebnisobjekte und startet keine Folgeoperation.

    .PARAMETER Result
    Erweiterte Vergleichsergebnisse aus Invoke-GovernanceRelationshipComparison -AssessmentContract.

    .OUTPUTS
    Kein Rückgabewert. Schreibt Member-, Handlungs-, Befund-, Onboarding-, Tenant- und Fehlerabschnitte über Write-Log.

    .NOTES
    Die vollständigen Zähler und Bewertungen bleiben über [D] Ausgabedetails und in den strukturierten Ergebnissen
    erhalten. Empfehlungen nennen ausschließlich die sichtbaren Optionen [1], [5] und [6]. Nicht konfigurierte Tenants
    sind rein informativ und erhöhen weder die Member- noch die Handlungsbedarfszähler.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $overview = Get-GovernanceMaintenanceOverview -Result $Result
    $versionArrow = if ((Get-ConsoleStyle).Unicode) { [string] [char] 0x2192 } else { '->' }

    # Der UntrackedTenant-Befund gehört der Operation und wird genau einmal aus dem autoritativen Ergebnis gelesen.
    $untracked = Get-GovernanceUntrackedTenantPresentation -Result $Result
    $untrackedVerified = (
        $untracked.Available -and
        $untracked.ClassificationState -eq 'Verified' -and
        [int] $untracked.UntrackedTenantCount -gt 0
    )
    $untrackedSuppressed = $untracked.Available -and $untracked.ClassificationState -eq 'Suppressed'

    # Ergebnisse in derselben Reihenfolge und Deduplizierung wie Get-GovernanceMaintenanceOverview aufbereiten, damit
    # Memberzeile, Zähler und Bewertungsdetails derselben Quelle stammen.
    $memberEntries = [System.Collections.Generic.List[object]]::new()
    $seenKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in @($Result | Where-Object { $null -ne $_ })) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $item -Name 'TenantId')
        }

        $memberFqdn = [string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantFqdn')

        if ([string]::IsNullOrWhiteSpace($memberFqdn)) {
            $memberFqdn = [string] (Get-SafeProperty -InputObject $item -Name 'Member')
        }

        $memberKey = if ($memberTenantId) { $memberTenantId } else { $memberFqdn }

        if ([string]::IsNullOrWhiteSpace($memberKey)) {
            $memberKey = "member-$($memberEntries.Count)"
        }

        if (-not $seenKeys.Add($memberKey)) {
            continue
        }

        $memberCounts = Get-SafeProperty -InputObject $item -Name 'Counts'

        if ($null -eq $memberCounts) {
            $memberCounts = Get-GovernanceComparisonCounts -Assessment @(
                Get-SafeArray -InputObject $item -Name 'Assessments'
            )
        }

        $memberEntries.Add([pscustomobject]@{
                Item   = $item
                Counts = $memberCounts
            })
    }

    Write-Log -Message ''
    Write-Log -Wrap -Message 'BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS'
    Write-Log -Wrap -Message '-------------------------------------'

    # Ohne Ergebnis gibt es keinen Memberbefund; ein klarer Hinweis ersetzt die frühere reine Nullzählerliste.
    if ($memberEntries.Count -eq 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'Keine Vergleichsergebnisse vorhanden.'
        return
    }

    # Bei mehreren geprüften Membern steht die Gesamtaussage vor den Memberblöcken; bei genau einem Member genügt die
    # Memberzeile selbst, weil sie dieselbe Aussage ohne Wiederholung trägt. Der Tenant-Zähler erscheint ausschließlich
    # bei belegtem Befund und niemals als Nullaussage einer unterdrückten Prüfung.
    if ([int] $overview.ProcessedMembers -gt 1) {
        $headerCounters = [System.Collections.Generic.List[string]]::new()
        $headerCounters.Add("Member geprüft: $($overview.ProcessedMembers)")
        $headerCounters.Add("Mit Handlungsbedarf: $($overview.ActionableMembers)")

        if ($untrackedVerified) {
            $headerCounters.Add("Nicht konfigurierte Tenants: $($untracked.UntrackedTenantCount)")
        }

        Write-GovernanceCounterLine -Item $headerCounters.ToArray()
    }

    $maintenanceEntries = @(
        $memberEntries |
            Where-Object {
                [string] (Get-SafeProperty -InputObject $_.Item -Name 'AssessmentState') -eq 'Maintenance'
            }
    )

    # Der Abschnitt der konfigurierten Member erscheint genau einmal und trennt die Memberbewertung sichtbar von der
    # Tenant-Einstufung. Die Memberreihenfolge bleibt unverändert die Reihenfolge der Ergebnisse. Ohne bewerteten Member
    # entfällt die Überschrift, damit kein leerer Abschnitt entsteht.
    if ($maintenanceEntries.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'KONFIGURIERTE MEMBER'
        Write-Log -Wrap -Message '===================='
    }

    # Je Member genau eine Identitätszeile und eine Zählerzeile; Current, Missing und Stale sind Pflichtangaben.
    foreach ($entry in $maintenanceEntries) {
        Write-Log -Message ''
        Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $entry.Item)
        Write-GovernanceCounterLine -Item @(
            "Current: $([int] (Get-SafeProperty -InputObject $entry.Counts -Name 'Current' -Default 0))"
            "Missing: $([int] (Get-SafeProperty -InputObject $entry.Counts -Name 'Missing' -Default 0))"
            "Stale: $([int] (Get-SafeProperty -InputObject $entry.Counts -Name 'Stale' -Default 0))"
        )
    }

    # Handlungsbedarf je Member: Stale wird zur Aktualisierung mit Versionsübergang, Missing zum rein informativen
    # Bereitstellungsangebot. Missing autorisiert keine Ausführung und erzeugt keine Template-Auswahl.
    $actionGroups = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $maintenanceEntries) {
        $updateLines = [System.Collections.Generic.List[string]]::new()
        $deploymentLines = [System.Collections.Generic.List[string]]::new()

        foreach ($assessment in @(Get-SafeArray -InputObject $entry.Item -Name 'Assessments')) {
            $relationshipState = [string] (Get-SafeProperty -InputObject $assessment -Name 'RelationshipState')
            $templateLabel = Format-GovernanceMaintenanceItemLabel -Item $assessment
            $targetVersion = Get-SafeProperty -InputObject $assessment -Name 'DesiredTemplateVersion'
            $targetText = if ($null -eq $targetVersion -or [string]::IsNullOrWhiteSpace([string] $targetVersion)) {
                'Version unbekannt'
            }
            else {
                "v$targetVersion"
            }

            if ($relationshipState -eq 'Stale') {
                $currentVersion = Get-SafeProperty -InputObject $assessment -Name 'CurrentRelationshipVersion'
                $currentText = if (
                    $null -eq $currentVersion -or
                    [string]::IsNullOrWhiteSpace([string] $currentVersion)
                ) {
                    'Version unbekannt'
                }
                else {
                    "v$currentVersion"
                }
                $updateLines.Add("$templateLabel | $currentText $versionArrow $targetText")
            }
            elseif (
                $relationshipState -eq 'Missing' -and
                -not [bool] (Get-SafeProperty -InputObject $assessment -Name 'TemplateEmpty' -Default $false)
            ) {
                # Ein leeres Template erzeugt bewusst kein Bereitstellungsangebot; der Zähler Missing bleibt unverändert.
                $deploymentLines.Add("$templateLabel | $targetText")
            }
        }

        if ($updateLines.Count -gt 0 -or $deploymentLines.Count -gt 0) {
            $actionGroups.Add([pscustomobject]@{
                    Identity    = Format-GovernanceMemberIdentity -Identity $entry.Item
                    Updates     = $updateLines.ToArray()
                    Deployments = $deploymentLines.ToArray()
                })
        }
    }

    if ($actionGroups.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'HANDLUNGSBEDARF'
        Write-Log -Wrap -Message '---------------'

        foreach ($group in $actionGroups) {
            # Die Member-Identität gruppiert den Handlungsbedarf, sobald der Bericht mehr als einen Member umfasst.
            # Bei genau einem geprüften Member steht sie bereits im Memberblock oben und würde hier nur wiederholt.
            if ([int] $overview.ProcessedMembers -gt 1) {
                Write-Log -Message ''
                Write-Log -Wrap -Message $group.Identity
            }

            if ($group.Updates.Count -gt 0) {
                Write-Log -Message ''
                Write-Log -Wrap -Message 'Aktualisieren:'

                foreach ($updateLine in $group.Updates) {
                    Write-Log -Indent 1 -Wrap -Message $updateLine
                }
            }

            if ($group.Deployments.Count -gt 0) {
                Write-Log -Message ''
                Write-Log -Wrap -Message 'Optional bereitstellen:'

                for ($deploymentIndex = 0; $deploymentIndex -lt $group.Deployments.Count; $deploymentIndex++) {
                    Write-Log -Indent 1 -Wrap -Message (
                        "$($deploymentIndex + 1). $($group.Deployments[$deploymentIndex])"
                    )
                }
            }
        }
    }

    # Ausnahmebefunde werden aus den strukturierten Bewertungen abgeleitet und mit stabilen IDs und Gründen gezeigt.
    $findings = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $maintenanceEntries) {
        foreach ($assessment in @(Get-SafeArray -InputObject $entry.Item -Name 'Assessments')) {
            $relationshipState = [string] (Get-SafeProperty -InputObject $assessment -Name 'RelationshipState')
            $requestState = [string] (Get-SafeProperty -InputObject $assessment -Name 'RequestState')
            $templateLabel = Format-GovernanceMaintenanceItemLabel -Item $assessment
            $templateId = ([string] (Get-SafeProperty -InputObject $assessment -Name 'TemplateId')).Trim()
            $reason = ([string] (Get-SafeProperty -InputObject $assessment -Name 'ClassificationReason')).Trim()
            $relationshipIds = @(Get-SafeArray -InputObject $assessment -Name 'RelationshipIds')
            $pendingRequestIds = @(Get-SafeArray -InputObject $assessment -Name 'PendingRequestIds')
            $requestIds = @(Get-SafeArray -InputObject $assessment -Name 'RequestIds')
            $relationshipIdText = if ($relationshipIds.Count -gt 0) {
                $relationshipIds -join ', '
            }
            else {
                'Beziehung ohne lesbare ID'
            }

            if ($relationshipState -eq 'Orphan') {
                $findings.Add([pscustomobject]@{
                        Category  = 'Orphan'
                        Primary   = "$relationshipIdText | $reason"
                        Secondary = @("Template-ID: $templateId")
                    })
            }
            elseif ($relationshipState -eq 'Empty') {
                $findings.Add([pscustomobject]@{
                        Category  = 'Empty'
                        Primary   = "$templateLabel | $reason"
                        Secondary = @(
                            "Beziehung-ID: $relationshipIdText"
                            "Template-ID: $templateId"
                        )
                    })
            }
            elseif ($relationshipState -eq 'OtherGroup') {
                $findings.Add([pscustomobject]@{
                        Category  = 'OtherGroup'
                        Primary   = "$templateLabel | $reason"
                        Secondary = @(
                            "Beziehung-ID: $relationshipIdText"
                            "Template-ID: $templateId"
                        )
                    })
            }
            elseif ($relationshipState -eq 'DataUnavailable') {
                $findings.Add([pscustomobject]@{
                        Category  = 'DataUnavailable'
                        Primary   = "$templateLabel | $reason"
                        Secondary = @("Template-ID: $templateId")
                    })
            }

            if ($requestState -in @('Pending', 'DuplicatePending')) {
                $findings.Add([pscustomobject]@{
                        Category  = 'PendingRequest'
                        Primary   = "$templateLabel | Ausstehender Request vorhanden"
                        Secondary = @("Request-ID: $($pendingRequestIds -join ', ')")
                    })
            }

            if ([bool] (Get-SafeProperty -InputObject $assessment -Name 'DuplicateActiveRelationships' -Default $false)) {
                $findings.Add([pscustomobject]@{
                        Category  = 'DuplicateActiveRelationships'
                        Primary   = "$templateLabel | $($relationshipIds.Count) aktive Beziehungen"
                        Secondary = @("Beziehungs-IDs: $($relationshipIds -join ', ')")
                    })
            }

            if ([bool] (Get-SafeProperty -InputObject $assessment -Name 'DuplicatePendingRequests' -Default $false)) {
                $findings.Add([pscustomobject]@{
                        Category  = 'DuplicatePendingRequests'
                        Primary   = "$templateLabel | $($pendingRequestIds.Count) ausstehende Requests"
                        Secondary = @("Request-IDs: $($pendingRequestIds -join ', ')")
                    })
            }

            if ($requestState -eq 'Unknown') {
                $findings.Add([pscustomobject]@{
                        Category  = 'UnknownRequest'
                        Primary   = "$templateLabel | $reason"
                        Secondary = @("Request-IDs: $($requestIds -join ', ')")
                    })
            }
        }
    }

    # Nur tatsächlich vorhandene Befundarten erscheinen; Nullzähler bleiben ausgeblendet.
    $findingCategories = @(
        [pscustomobject]@{ Name = 'Orphan'; Label = 'Orphan'; Count = [int] $overview.Orphan }
        [pscustomobject]@{ Name = 'Empty'; Label = 'Empty'; Count = [int] $overview.Empty }
        [pscustomobject]@{ Name = 'OtherGroup'; Label = 'OtherGroup'; Count = [int] $overview.OtherGroup }
        [pscustomobject]@{ Name = 'PendingRequest'; Label = 'PendingRequest'; Count = [int] $overview.PendingRequest }
        [pscustomobject]@{ Name = 'DuplicateActiveRelationships'; Label = 'Doppelte Beziehungen'; Count = [int] $overview.DuplicateRelationships }
        [pscustomobject]@{ Name = 'DuplicatePendingRequests'; Label = 'Doppelte Requests'; Count = [int] $overview.DuplicateRequests }
        [pscustomobject]@{ Name = 'UnknownRequest'; Label = 'Unklarer Requeststatus'; Count = [int] $overview.UnknownRequest }
        [pscustomobject]@{ Name = 'DataUnavailable'; Label = 'Daten nicht verfügbar'; Count = [int] $overview.DataUnavailable }
    )
    $visibleCategories = @($findingCategories | Where-Object { $_.Count -gt 0 })

    if ($visibleCategories.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'WEITERE BEFUNDE'
        Write-Log -Wrap -Message '---------------'
        Write-GovernanceCounterLine -Item ([string[]] @(
                $visibleCategories | ForEach-Object { "$($_.Label): $($_.Count)" }
            ))

        foreach ($category in $visibleCategories) {
            $categoryFindings = @($findings | Where-Object { $_.Category -eq $category.Name })

            Write-Log -Message ''
            Write-Log -Wrap -Message "$($category.Label):"

            if ($categoryFindings.Count -eq 0) {
                # Der Zähler stammt aus einer Memberbewertung ohne Einzelbewertung; es wird nichts erfunden.
                Write-Log -Indent 1 -Wrap -Message 'Keine Einzelbewertung verfügbar.'
                continue
            }

            foreach ($finding in $categoryFindings) {
                Write-Log -Indent 1 -Wrap -Message $finding.Primary

                foreach ($secondaryLine in @($finding.Secondary)) {
                    if ([string]::IsNullOrWhiteSpace($secondaryLine)) {
                        continue
                    }

                    Write-Log -Indent 2 -Wrap -Message $secondaryLine
                }
            }
        }

        # Nächste Schritte nur für Befunde mit einer sichtbaren Folgeoption; keine pauschale Empfehlungsliste.
        # Die Empfehlung hängt am tatsächlich angezeigten Befund, damit Zähler und Zeilen übereinstimmen.
        $nextSteps = [System.Collections.Generic.List[string]]::new()

        if (@($findings | Where-Object { $_.Category -in @('Orphan', 'Empty') }).Count -gt 0) {
            $nextSteps.Add(
                'Nächster Schritt: Option [6] Remove-GovernanceRelationshipCandidate für verwaiste und leere Beziehungen.'
            )
        }

        if (@($findings | Where-Object { $_.Category -eq 'PendingRequest' }).Count -gt 0) {
            $nextSteps.Add(
                'Nächster Schritt: Option [5] Update-GovernanceRelationship für ausstehende Requests.'
            )
        }

        if ($nextSteps.Count -gt 0) {
            Write-Log -Message ''

            foreach ($nextStep in $nextSteps) {
                Write-Log -Wrap -Message $nextStep
            }
        }
    }

    if (@($overview.OnboardingRequired).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'ONBOARDING ERFORDERLICH'
        Write-Log -Wrap -Message '-----------------------'

        for ($index = 0; $index -lt @($overview.OnboardingRequired).Count; $index++) {
            if ($index -gt 0) {
                Write-Log -Message ''
            }

            $row = @($overview.OnboardingRequired)[$index]
            Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $row)
            Write-Log -Indent 1 -Wrap -Message 'Nächster Schritt: Option [1] Invoke-GovernanceTenantOnboarding'
        }
    }

    if (@($overview.PendingOnboarding).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'AUSSTEHENDES ONBOARDING'
        Write-Log -Wrap -Message '-----------------------'

        for ($index = 0; $index -lt @($overview.PendingOnboarding).Count; $index++) {
            if ($index -gt 0) {
                Write-Log -Message ''
            }

            $row = @($overview.PendingOnboarding)[$index]
            Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $row)
            Write-Log -Indent 1 -Wrap -Message 'Nächster Schritt: Option [1] Invoke-GovernanceTenantOnboarding'
        }
    }

    if (@($overview.FailedMember).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'FEHLGESCHLAGENE MEMBER'
        Write-Log -Wrap -Message '----------------------'

        for ($index = 0; $index -lt @($overview.FailedMember).Count; $index++) {
            if ($index -gt 0) {
                Write-Log -Message ''
            }

            $failure = @($overview.FailedMember)[$index]
            Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $failure)
            Write-Log -Indent 1 -Wrap -Message "Fehler: $(Protect-SensitiveText -Value $failure.Message)"
        }

        Write-Log -Message ''
        Write-Log -Wrap -Message 'Die Gesamtbewertung ist unvollständig. Fehlgeschlagene Member müssen geprüft werden.'
    }

    # "Keine Abweichungen festgestellt." nur bei einem echten Null-Abweichungs-Ausgang: alle geprüften Member aktuell,
    # keine Ausnahmebefunde, kein Onboarding und keine fehlgeschlagene Bewertung. Liegt ein belegter Tenant-Befund vor,
    # gilt die Aussage ausdrücklich nur für die konfigurierten Member; eine unterdrückte Prüfung erlaubt keine
    # Gesamtaussage über die Abwesenheit von Abweichungen.
    $noDeviations = (
        [int] $overview.ProcessedMembers -gt 0 -and
        [int] $overview.FailedMembers -eq 0 -and
        [int] $overview.OnboardingRequiredMembers -eq 0 -and
        [int] $overview.PendingOnboardingMembers -eq 0 -and
        [int] $overview.ActionableMembers -eq 0 -and
        [int] $overview.OtherGroup -eq 0
    )

    if ($noDeviations) {
        Write-Log -Message ''

        if ($untrackedVerified) {
            Write-Log -Wrap -Message 'Keine Abweichungen bei konfigurierten Membern.'
        }
        elseif (-not $untrackedSuppressed) {
            Write-Log -Wrap -Message 'Keine Abweichungen festgestellt.'
        }
    }

    # Nicht konfigurierte Tenants erscheinen ausschließlich bei belegtem Befund. Die Sammlung stammt unverändert aus dem
    # autoritativen Ergebnis; sie wird weder aus Memberbewertungen rekonstruiert noch je Member erneut gezählt.
    if ($untrackedVerified) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'NICHT KONFIGURIERTE TENANTS'
        Write-Log -Wrap -Message '=========================='

        foreach ($tenant in @($untracked.UntrackedTenants)) {
            if ($null -eq $tenant) {
                continue
            }

            $tenantRelationships = @(Get-SafeArray -InputObject $tenant -Name 'Relationships')
            $tenantState = [string] (Get-SafeProperty -InputObject $tenant -Name 'ConfigurationState')
            $tenantStateText = if ([string]::IsNullOrWhiteSpace($tenantState)) { 'UntrackedTenant' } else { $tenantState }

            Write-Log -Message ''
            Write-Log -Wrap -Message (Format-GovernanceUntrackedTenantIdentity -Tenant $tenant)
            Write-Log -Wrap -Message "Status: $tenantStateText"
            Write-Log -Wrap -Message "Aktive Beziehungen: $([int] (Get-SafeProperty -InputObject $tenant -Name 'ActiveRelationshipCount' -Default $tenantRelationships.Count))"

            foreach ($tenantRelationship in $tenantRelationships) {
                if ($null -eq $tenantRelationship) {
                    continue
                }

                $relationshipLine = Format-GovernanceUntrackedRelationshipLine -Relationship $tenantRelationship -TemplateInventoryComplete $untracked.TemplateInventoryComplete
                Write-Log -Indent 1 -Wrap -Message $relationshipLine.Line

                # Ein auffälliger Template-Zustand nennt seinen Grund auch ohne -Diagnostic.
                if (-not [string]::IsNullOrWhiteSpace([string] $relationshipLine.Reason)) {
                    Write-Log -Indent 2 -Wrap -Message ([string] $relationshipLine.Reason)
                }
            }
        }
    }

    # Eine unterdrückte Prüfung erscheint als Hinweis mit dem tatsächlichen Grund. Sie wird nie als belegter Leerbefund
    # und nie als Nullzähler dargestellt. Der Unterdrückungsgrund steht bereits in den Diagnosen; er wird deshalb genau
    # einmal genannt und nicht als zusätzliche Diagnosezeile wiederholt.
    if ($untrackedSuppressed) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'HINWEIS'
        Write-Log -Wrap -Message '-------'
        Write-Log -Level WARN -Wrap -Message 'Die Prüfung auf nicht konfigurierte Tenants konnte nicht vollständig durchgeführt werden.'

        $suppressionReason = ([string] $untracked.Reason).Trim()
        $shownReasons = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        if (-not [string]::IsNullOrWhiteSpace($suppressionReason)) {
            Write-Log -Wrap -Message "Grund: $suppressionReason"
            $null = $shownReasons.Add($suppressionReason)
        }

        foreach ($suppressionText in @($untracked.Diagnostics)) {
            $diagnosticValue = ([string] $suppressionText).Trim()

            if ([string]::IsNullOrWhiteSpace($diagnosticValue) -or -not $shownReasons.Add($diagnosticValue)) {
                continue
            }

            Write-Log -Indent 1 -Wrap -Message $diagnosticValue
        }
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
    Write-Log -Wrap -Message 'AKTUALISIERUNGSPLAN'
    Write-Log -Wrap -Message '-------------------'

    $summaryCounters = [System.Collections.Generic.List[string]]::new()

    foreach ($summaryEntry in @(
            @{ Label = 'Ausgewählte Member:'; Value = $planOverview.SelectedMembers }
            @{ Label = 'Betroffene Member:'; Value = $planOverview.AffectedMembers }
            @{ Label = 'Updates erforderlich:'; Value = $planOverview.UpdatesRequired }
            @{ Label = 'Bereits ausstehend:'; Value = $planOverview.ExistingPending }
            @{ Label = 'Neu anzulegende Requests:'; Value = $planOverview.NewRequests }
            @{ Label = 'Blockierte Member:'; Value = $planOverview.BlockedMembers }
            @{ Label = 'Blockierte Elemente:'; Value = $planOverview.BlockedItems }
        )) {
        $summaryCounters.Add("$($summaryEntry.Label) $($summaryEntry.Value)")
    }

    if ([int] $planOverview.AcceptedUnverified -gt 0) {
        $summaryCounters.Add("Bereits angenommen, nur Verifikation: $($planOverview.AcceptedUnverified)")
    }

    if ([int] $planOverview.ExcludedItems -gt 0) {
        $summaryCounters.Add("Ausgeschlossene Elemente: $($planOverview.ExcludedItems)")
    }

    # Die Gesamtzähler stehen gepackt in wenigen Zeilen; jeder Zähler behält Bezeichnung und Wert.
    Write-GovernanceCounterLine -Item $summaryCounters.ToArray()
    $planRows = @($planOverview.MemberRows)

    for ($rowIndex = 0; $rowIndex -lt $planRows.Count; $rowIndex++) {
        $planRow = $planRows[$rowIndex]
        $memberNumber = $rowIndex + 1
        Write-Log -Message ''
        Write-Log -Wrap -Message "[$memberNumber] $(Format-GovernanceMemberIdentity -Identity $planRow)"
        $rowCounters = [System.Collections.Generic.List[string]]::new()
        $rowCounters.AddRange([string[]] @(
                "Missing: $($planRow.Missing)"
                "Stale: $($planRow.Stale)"
                "Pending: $($planRow.ExistingPending)"
                "Blockiert: $($planRow.BlockedItems)"
            ))

        foreach ($optionalCounter in @(
                @{ Label = 'Angenommen:'; Value = [int] $planRow.AcceptedUnverified }
                @{ Label = 'Aktuell:'; Value = [int] $planRow.Current }
                @{ Label = 'Ausgeschlossen:'; Value = [int] $planRow.ExcludedItems }
                @{ Label = 'Nur Bereinigung:'; Value = [int] $planRow.CleanupOnly }
                @{ Label = 'Nur Onboarding:'; Value = [int] $planRow.OnboardingOnly }
            )) {
            if ($optionalCounter.Value -gt 0) {
                $rowCounters.Add("$($optionalCounter.Label) $($optionalCounter.Value)")
            }
        }

        Write-GovernanceCounterLine -Item $rowCounters.ToArray() -Indent 2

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
            Write-Log -Indent 2 -Wrap -Message 'Keine fehlenden, veralteten oder blockierten Elemente.'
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

            Write-Log -Indent 2 -Wrap -Message "$itemMarker $(Format-GovernanceMaintenanceItemLabel -Item $displayItem)"

            foreach ($detailLine in $detailLines) {
                Write-Log -Indent 2 -Wrap -WrapIndent 18 -Message ($detailPrefix + $detailLine)
            }

            foreach ($historyDetailLine in $historyDetailLines) {
                Write-Log -Indent 2 -OperationalDetail -Wrap -WrapIndent 4 -Message ($detailPrefix + $historyDetailLine)
            }
        }
    }

    $planConsistent = [bool] (Get-SafeProperty -InputObject $Consistency -Name 'Consistent' -Default $true)

    if ($null -ne $Consistency -and -not $planConsistent) {
        Write-Log -Message ''
        Write-Log -Level ERROR -Wrap -Message 'PLAN-KONSISTENZPRÜFUNG FEHLGESCHLAGEN'
        Write-Log -Wrap -Message '-------------------------------------'
        Write-Log -Wrap -Message 'Die angezeigten Elemente stimmen nicht mit den Plan-Zählern überein.'
        Write-Log -Wrap -Message (
            'Es wird keine Bestätigung angeboten, kein Member angemeldet und keine Graph-Schreibanforderung gesendet.'
        )

        foreach ($consistencyDiagnostic in @(Get-SafeArray -InputObject $Consistency -Name 'Diagnostics')) {
            Write-Log -Indent 1 -Wrap -Message ([string] $consistencyDiagnostic)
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

function Test-GovernanceMaintenanceUpdateNoAction {
    <#
    .SYNOPSIS
    Erkennt einen echten Null-Aktions-Ausgang der sichtbaren Option [5].

    .DESCRIPTION
    Diese rein lokale Prüffunktion liest ausschließlich die bereits aggregierten Zähler und Itemzustände aus
    Get-GovernanceMaintenanceUpdateOverview. Sie meldet nur dann einen Null-Aktions-Ausgang, wenn kein ausführbarer
    Plan, keine ausstehende oder blockierte Arbeit, kein Fehler, keine ausgeschlossenen OtherGroup-Elemente und keine
    ausschließlich über Option [1] oder [6] bearbeitbaren Elemente vorliegen. Sie klassifiziert nicht neu, ruft
    Microsoft Graph nicht auf und verändert keine Ergebnisobjekte.

    .PARAMETER Overview
    Aggregierte Übersicht aus Get-GovernanceMaintenanceUpdateOverview.

    .OUTPUTS
    System.Boolean. True nur bei einem echten Null-Aktions-Ausgang.

    .NOTES
    Blockierte Elemente, ausstehende Requests, Fehler, OtherGroup-Ausschlüsse sowie Onboarding- und Bereinigungshinweise
    verhindern die knappe Darstellung bewusst, damit keine Warnung und kein nächster Schritt verloren geht.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Overview
    )

    # Ohne geprüften Member gibt es keinen Null-Aktions-Ausgang, sondern einen leeren Lauf.
    if ([int] (Get-SafeProperty -InputObject $Overview -Name 'ProcessedMembers' -Default 0) -le 0) {
        return $false
    }

    # Jeder dieser Zähler steht für ausführbare, ausstehende, blockierte, fehlgeschlagene oder ausgeschlossene Arbeit.
    $counterNames = @(
        'UpdatesRequired'
        'PendingRequestsFound'
        'RequestsCreated'
        'RequestCreationFailed'
        'RequestsAccepted'
        'RequestsSkipped'
        'RequestAcceptanceFailed'
        'RelationshipsVerified'
        'RelationshipVerificationFailed'
        'RequestsStillPending'
        'AcceptedUnverified'
        'BlockedItems'
        'ExcludedItems'
        'IgnoredOtherGroup'
        'UpdatedMembers'
        'PartiallyUpdatedMembers'
        'PendingApprovalMembers'
        'SkippedMembers'
        'BlockedMembers'
        'FailedMembers'
    )

    foreach ($counterName in $counterNames) {
        if ([int] (Get-SafeProperty -InputObject $Overview -Name $counterName -Default 0) -ne 0) {
            return $false
        }
    }

    if (@(Get-SafeArray -InputObject $Overview -Name 'BlockedItemDetails').Count -gt 0) {
        return $false
    }

    if (@(Get-SafeArray -InputObject $Overview -Name 'Transitions').Count -gt 0) {
        return $false
    }

    # Onboarding- und Bereinigungselemente tragen eigene nächste Schritte und dürfen nicht als "keine Änderung" gelten.
    foreach ($item in @(Get-SafeArray -InputObject $Overview -Name 'Items')) {
        $itemState = [string] (Get-SafeProperty -InputObject $item -Name 'State')

        if ($itemState -in @('OnboardingOnly', 'CleanupOnly')) {
            return $false
        }
    }

    foreach ($memberRow in @(Get-SafeArray -InputObject $Overview -Name 'MemberRows')) {
        if (-not [string]::IsNullOrWhiteSpace([string] (Get-SafeProperty -InputObject $memberRow -Name 'Error'))) {
            return $false
        }
    }

    return $true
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
    Liegt ein echter Null-Aktions-Ausgang vor, zeigt die Funktion nur Memberzahl, erforderliche Aktualisierungen und
    den Hinweis "Keine Änderungen erforderlich."; andernfalls bleibt die vollständige Darstellung unverändert.

    .PARAMETER Result
    Finale Ergebnisse aus Invoke-GovernanceMaintenanceUpdate.

    .PARAMETER SuppressNoActionNotice
    Unterdrückt im Null-Aktions-Fall ausschließlich den abschließenden Hinweis, wenn direkt danach der gemeinsame
    Abschlussblock denselben Ausgang als Ergebniszeile zeigt. Die Zähler bleiben unverändert sichtbar.

    .OUTPUTS
    Kein Rückgabewert.

    .NOTES
    Empfehlungen verweisen auf [1], [3], [4], [5] und den künftig verfügbaren Cleanup-Bereich [6]. Die
    Übergangsbezeichnungen ändern keine Verifikationsregel.
    #>
    param(
        [AllowEmptyCollection()]
        [object[]] $Result = @(),

        [switch] $SuppressNoActionNotice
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
    Write-Log -Wrap -Message 'AKTUALISIERUNGSERGEBNIS'
    Write-Log -Wrap -Message '-----------------------'

    # Ein echter Null-Aktions-Ausgang wird knapp dargestellt: keine 20 Nullzähler, keine reine Null-Member-Zeile.
    # Sobald ausführbare, ausstehende, blockierte, fehlgeschlagene oder ausgeschlossene Arbeit vorliegt, bleibt die
    # vollständige Darstellung unverändert.
    if (Test-GovernanceMaintenanceUpdateNoAction -Overview $overview) {
        Write-GovernanceCounterLine -Item @(
            "Member geprüft: $($overview.ProcessedMembers)"
            "Aktualisierungen erforderlich: $($overview.UpdatesRequired)"
        )

        # Der gemeinsame Abschlussblock zeigt denselben Ausgang als Ergebniszeile; der Hinweis erscheint dann nur dort.
        if (-not $SuppressNoActionNotice) {
            Write-Log -Message ''
            Write-Log -Wrap -Message 'Keine Änderungen erforderlich.'
        }

        return
    }

    # Member- und Requestzähler stehen gepackt in wenigen Zeilen; Bezeichnungen und Werte bleiben unverändert.
    Write-GovernanceCounterLine -Item @(
        "Verarbeitete Member: $($overview.ProcessedMembers)"
        "Aktualisiert: $($overview.UpdatedMembers)"
        "Bereits aktuell: $($overview.CurrentMembers)"
        "Teilweise aktualisiert: $($overview.PartiallyUpdatedMembers)"
        "Genehmigung ausstehend: $($overview.PendingApprovalMembers)"
        "Übersprungen: $($overview.SkippedMembers)"
        "Blockierte Member: $($overview.BlockedMembers)"
        "Fehlgeschlagen: $($overview.FailedMembers)"
    )
    $requestCounters = [System.Collections.Generic.List[string]]::new()
    $requestCounters.AddRange([string[]] @(
            "Updates erforderlich: $($overview.UpdatesRequired)"
            "Requests gefunden: $($overview.PendingRequestsFound)"
            "Requests erstellt: $($overview.RequestsCreated)"
            "Request-Erstellung fehlgeschlagen: $($overview.RequestCreationFailed)"
            "Requests angenommen: $($overview.RequestsAccepted)"
            "Requests übersprungen: $($overview.RequestsSkipped)"
            "Annahme fehlgeschlagen: $($overview.RequestAcceptanceFailed)"
            "Beziehungen verifiziert: $($overview.RelationshipsVerified)"
            "Verifizierung fehlgeschlagen: $($overview.RelationshipVerificationFailed)"
            "Weiterhin ausstehend: $($overview.RequestsStillPending)"
            "Blockierte Elemente: $($overview.BlockedItems)"
        ))

    if ([int] (Get-SafeProperty -InputObject $overview -Name 'ExcludedItems' -Default 0) -gt 0) {
        $requestCounters.Add("Ausgeschlossene Elemente: $($overview.ExcludedItems)")
    }

    if ($overview.AcceptedUnverified -gt 0) {
        $requestCounters.Add("Angenommen, noch unbestätigt: $($overview.AcceptedUnverified)")
    }

    Write-GovernanceCounterLine -Item $requestCounters.ToArray()

    if (@($overview.MemberRows).Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'MEMBER-ÜBERSICHT'
        Write-Log -Wrap -Message '----------------'

        for ($index = 0; $index -lt @($overview.MemberRows).Count; $index++) {
            $row = @($overview.MemberRows)[$index]
            $identity = Format-GovernanceMemberIdentity -Identity $row
            $excludedSuffix = ''

            if ([int] (Get-SafeProperty -InputObject $row -Name 'ExcludedItems' -Default 0) -gt 0) {
                $excludedSuffix = " | Ausgeschlossen $($row.ExcludedItems)"
            }

            Write-Log -Wrap -Message "[$($index + 1)] $identity | $($row.Status)"
            Write-Log -Indent 1 -Wrap -Message (
                "Updates $($row.UpdatesRequired) | Verifiziert $($row.RelationshipsVerified) | " +
                "Ausstehend $($row.RequestsStillPending) | Blockierte Elemente $($row.BlockedItems)$excludedSuffix"
            )

            if (-not [string]::IsNullOrWhiteSpace([string] $row.Error)) {
                Write-Log -Indent 1 -Wrap -Message "Fehler: $(Protect-SensitiveText -Value $row.Error)"
            }
        }
    }

    $transitionRows = @(Get-SafeArray -InputObject $overview -Name 'Transitions')

    if ($transitionRows.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'BEZIEHUNGSÜBERGANG'
        Write-Log -Wrap -Message '------------------'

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
            Write-Log -Wrap -WrapIndent 20 -Message (
                "[$($transitionIndex + 1)] " +
                (& $formatLine 'Member:' (Format-GovernanceMemberIdentity -Identity $transitionRow) 20)
            )
            Write-Log -Indent 2 -Wrap -WrapIndent 20 -Message (
                & $formatLine 'Template:' (Format-GovernanceMaintenanceItemLabel -Item $transitionRow) 20
            )
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Zielversion:' $targetVersion 20)
            Write-Log -Indent 2 -Wrap -WrapIndent 20 -Message (
                & $formatLine 'Ausgangsbeziehung:' (Format-GovernanceRelationshipEvidence @baselineParameters) 20
            )
            Write-Log -Indent 2 -Wrap -WrapIndent 20 -Message (
                & $formatLine 'Endbeziehung:' (Format-GovernanceRelationshipEvidence @finalParameters) 20
            )
            Write-Log -Indent 2 -Wrap -WrapIndent 20 -Message (
                & $formatLine 'Übergang:' (
                    Get-GovernanceMaintenanceTransitionLabel -TransitionType ([string] $transitionRow.TransitionType)
                ) 20
            )
        }
    }

    $blockedRows = @(Get-SafeArray -InputObject $overview -Name 'BlockedItemDetails')

    if ($blockedRows.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'BLOCKIERTE ELEMENTE'
        Write-Log -Wrap -Message '-------------------'

        for ($blockedIndex = 0; $blockedIndex -lt $blockedRows.Count; $blockedIndex++) {
            $blockedRow = $blockedRows[$blockedIndex]
            Write-Log -Wrap -Message (
                "[$($blockedIndex + 1)] $(Format-GovernanceMemberIdentity -Identity $blockedRow) | " +
                (Format-GovernanceMaintenanceItemLabel -Item $blockedRow)
            )
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Zustand:' $blockedRow.StateText 18)
            $blockedRequestState = [string] (Get-SafeProperty -InputObject $blockedRow -Name 'RequestState')

            if ([string]::IsNullOrWhiteSpace($blockedRequestState)) {
                $blockedRequestState = [string] $blockedRow.InitialRequestState
            }

            if (
                -not [string]::IsNullOrWhiteSpace($blockedRequestState) -and
                $blockedRequestState -ne 'None'
            ) {
                Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Requestzustand:' $blockedRequestState 18)
            }

            Write-Log -Indent 2 -Wrap -WrapIndent 18 -Message (& $formatLine 'Grund:' $blockedRow.Reason 18)

            foreach ($blockedDiagnostic in @($blockedRow.Diagnostics | Where-Object { $null -ne $_ })) {
                Write-Log -Indent 2 -Wrap -WrapIndent 18 -Message (& $formatLine 'Diagnose:' ([string] $blockedDiagnostic) 18)
            }

            Write-Log -Indent 2 -Wrap -WrapIndent 18 -Message (& $formatLine 'Nächster Schritt:' $blockedRow.Recommendation 18)
        }
    }

    Write-Log -Message ''
    Write-Log -Wrap -Message 'NÄCHSTE SCHRITTE'
    Write-Log -Wrap -Message '----------------'

    if (
        $overview.PendingApprovalMembers -gt 0 -or
        $overview.RequestsStillPending -gt 0 -or
        $overview.AcceptedUnverified -gt 0
    ) {
        Write-Log -Wrap -Message 'Option [5] erneut ausführen, um gültige ausstehende Requests oder Verifikationen fortzusetzen.'
    }

    if (
        $overview.RequestCreationFailed -gt 0 -or
        $overview.RequestAcceptanceFailed -gt 0 -or
        $overview.RelationshipVerificationFailed -gt 0
    ) {
        Write-Log -Wrap -Message 'Fehlgeschlagene Schritte anhand der Diagnose prüfen und Option [5] danach erneut ausführen.'
    }

    if (
        @(
            $overview.Items |
                Where-Object {
                    [string] $_.State -eq 'OnboardingOnly'
                }
        ).Count -gt 0
    ) {
        Write-Log -Wrap -Message 'Option [1] für Initial- oder ausstehendes Onboarding verwenden.'
    }

    if (
        @(
            $overview.Items |
                Where-Object {
                    [string] $_.State -eq 'CleanupOnly'
                }
        ).Count -gt 0
    ) {
        Write-Log -Wrap -Message 'Orphan/Empty bleibt unverändert; Option [6] Remove-GovernanceRelationshipCandidate verwenden.'
    }

    if ([int] (Get-SafeProperty -InputObject $overview -Name 'ExcludedItems' -Default 0) -gt 0) {
        Write-Log -Wrap -Message 'Ausgeschlossene OtherGroup-Elemente sind kein Fehler und bleiben durch Option [5] unverändert.'
    }


    if ($overview.FailedMembers -gt 0 -or $overview.BlockedItems -gt 0) {
        Write-Log -Wrap -Message 'Diagnosen und blockierte Elemente vor einem erneuten Lauf prüfen.'
    }

    if (
        $overview.UpdatesRequired -eq 0 -and
        $overview.RequestsStillPending -eq 0 -and
        $overview.FailedMembers -eq 0 -and
        $overview.BlockedItems -eq 0
    ) {
        Write-Log -Wrap -Message 'Es sind keine fehlenden oder veralteten Beziehungen zu aktualisieren.'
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
    Write-Log -Wrap -Message 'REQUEST-ZUSAMMENFASSUNG'
    Write-Log -Wrap -Message '-----------------------'
    Write-GovernanceCounterLine -Item @(
        "Verarbeitete Member: $($overview.ProcessedMembers)"
        "Erfolgreich verarbeitet: $($overview.SuccessfulMembers)"
        "Fehlgeschlagene Member: $($overview.FailedMembers)"
    )
    Write-GovernanceCounterLine -Item @(
        "Missing erkannt: $($overview.Missing)"
        "Stale erkannt: $($overview.Stale)"
        "Bereits ausstehend: $($overview.ExistingPending)"
        "Requests erforderlich: $($overview.RequestsRequired)"
        "Requests erstellt: $($overview.RequestsCreated)"
        "Requests fehlgeschlagen: $($overview.RequestsFailed)"
    )
    Write-Log -Message ''
    Write-Log -Wrap -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Wrap -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        $memberText = [string] $row.Member

        if ([int] $row.Required -eq 0) {
            $pendingSuffix = if ([int] $row.StillPending -gt 0) {
                " | Bereits ausstehend $($row.StillPending)"
            }
            else {
                ''
            }
            Write-Log -Wrap -Message "$memberText | Keine Request-Erstellung erforderlich$pendingSuffix"
            continue
        }

        Write-Log -Wrap -WrapIndent 4 -Message (
            "$memberText | Missing $($row.Missing) | Stale $($row.Stale) | " +
            "Bereits ausstehend $($row.ExistingPending) | Erstellt $($row.Created) | Fehlgeschlagen $($row.Failed)"
        )
    }

    if ([int] $overview.RequestsStillPending -gt 0) {
        Write-Log -Message ''
        Write-Log -Wrap -Message 'NÄCHSTER SCHRITT'
        Write-Log -Wrap -Message '----------------'
        Write-Log -Wrap -Message (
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
    Write-Log -Wrap -Message 'ANNAHME-ZUSAMMENFASSUNG'
    Write-Log -Wrap -Message '-----------------------'
    Write-GovernanceCounterLine -Item @(
        "Verarbeitete Member: $($overview.ProcessedMembers)"
        "Erfolgreich verarbeitet: $($overview.SuccessfulMembers)"
        "Fehlgeschlagene Member: $($overview.FailedMembers)"
    )
    Write-GovernanceCounterLine -Item @(
        "Requests gefunden: $($overview.RequestsFound)"
        "Angenommen: $($overview.RequestsAccepted)"
        "Übersprungen: $($overview.RequestsSkipped)"
        "Annahme fehlgeschlagen: $($overview.RequestAcceptanceFailed)"
        "Erfolgreich verifiziert: $($overview.RelationshipsVerified)"
        "Verifizierung fehlgeschlagen: $($overview.RelationshipVerificationFailed)"
        "Weiterhin ausstehend: $($overview.RequestsStillPending)"
    )
    Write-Log -Message ''
    Write-Log -Wrap -Message 'MEMBER-ÜBERSICHT'
    Write-Log -Wrap -Message '----------------'

    foreach ($row in @($overview.MemberRows)) {
        Write-Log -Wrap -WrapIndent 4 -Message (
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

    # Einzelne Rollenzuweisungen und Anwendungen zusätzlich als fachliche Detailzeilen für die Logdatei schreiben.
    foreach ($assignment in @(Get-SnapshotAssignment -Snapshot $Request.Snapshot)) {
        Write-Log -OperationalDetail -Message (
            "  Rollenzuweisung: Gruppe $(Get-SnapshotGroupText -Assignment $assignment): " +
            (@($assignment.RoleNames) -join ', ')
        )
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        Write-Log -OperationalDetail -Message (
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
    Die Zählwerte (Managed, OtherGroup, UntrackedTemplate, UnmanagedPrefix, DefaultSkipped) aus Get-ManagedTemplate.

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

    Write-Log -OperationalDetail -Message "Template-Plan für ${Member} (Gruppe $Group, Präfix ${Prefix}); es wird nichts gesendet:"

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

        Write-Log -OperationalDetail -Message (& $formatRow $headerRow)
        Write-Log -OperationalDetail -Message (@($columns | ForEach-Object { '-' * $width[$_] }) -join ' ')

        foreach ($row in $rows) {
            Write-Log -OperationalDetail -Message (& $formatRow $row)
        }
    }

    # Nicht nachverfolgte Templates (ohne Namenskonvention) werden nur genannt, wenn es sie gibt.
    $untrackedCount = [int] $Statistic['UntrackedTemplate']
    $untrackedText = if ($untrackedCount -gt 0) { "nicht nachverfolgt: $untrackedCount, " } else { '' }

    Write-Log -OperationalDetail -Message (
        "Templates im Master für Präfix ${Prefix}: verwaltet: $($Statistic.Managed), " +
        "ignoriert (andere Gruppen): $($Statistic.OtherGroup), " +
        $untrackedText +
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

    if ($untrackedCount -gt 0) {
        $headParts.Add("$untrackedCount nicht nachverfolgt")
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
    Write-Log -Wrap -Message 'ONBOARDING-STATUS'
    Write-Log -Wrap -Message '-----------------'
    Write-Log -Wrap -Message 'Übersicht der konfigurierten Member und ihres aktuellen Onboarding-Status'
    Write-GovernanceCounterLine -Item @(
        "Konfigurierte Member: $($overview.ConfiguredMembers)"
        "Bereits onboardet: $($overview.AlreadyOnboarded)"
        "Onboarding ausstehend: $($overview.PendingOnboarding)"
        "Noch nicht onboardet: $($overview.NotOnboarded)"
        "Nicht auflösbar: $($overview.ResolutionFailed)"
    )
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
        Write-Log -Wrap -Message 'ONBOARDING-KANDIDAT AUSWÄHLEN'
        Write-Log -Wrap -Message '-----------------------------'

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
        Write-Log -Symbol Wait -Wrap -Message 'Member auswählen:'
        $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
        $answer = if ($null -eq ($raw = $ui.ReadLine())) { '' } else { ([string] $raw).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }

        $position = 0

        if ([int]::TryParse($answer, [ref] $position) -and $position -ge 1 -and $position -le $eligible.Count) {
            return $eligible[$position - 1]
        }

        Write-Log -Level WARN -Wrap -Message 'Bitte eine sichtbare Member-Nummer oder [H] eingeben.'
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
    Write-Log -Wrap -Message 'Ergebnis der in diesem Lauf ausgewählten Onboarding-Vorgänge'
    Write-GovernanceCounterLine -Item @($summary | ForEach-Object { "$($_.Label): $($_.Count)" })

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

        Write-Log -Message ''
        Write-Log -Message $section.Title
        Write-Log -Message $section.Underline

        # Kompakte No-change-Liste ohne Leerzeilen zwischen den Einträgen skaliert für viele bereits onboardete Member.
        if ($section.Status -eq 'AlreadyOnboarded') {
            for ($index = 0; $index -lt $sectionItems.Count; $index++) {
                $item = $sectionItems[$index]
                $identity = & $getMemberIdentity -Item $item
                $activeRelationshipCount = [int] (
                    Get-SafeProperty -InputObject $item -Name 'RelationshipsVerified' -Default 0
                )
                Write-Log -Wrap -Message "[$($index + 1)] $identity | Aktive Beziehungen: $activeRelationshipCount"
            }

            Write-Log -Wrap -Message 'Für diese Member ist keine Onboarding-Aktion erforderlich.'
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
            Write-Log -Wrap -Message "[$($index + 1)] $identity"

            switch ($section.Status) {
                'Onboarded' {
                    Write-GovernanceCounterLine -Indent 1 -Item @(
                        "Erwartete Beziehungen: $expected"
                        "Verifizierte Beziehungen: $verified"
                    )
                    Write-GovernanceCounterLine -Indent 1 -Item @(
                        "Requests gefunden: $requestsFound"
                        "Requests erstellt: $requestsCreated"
                        "Requests angenommen: $requestsAccepted"
                    )
                }
                'PendingOnboarding' {
                    $pendingReason = if ([string]::IsNullOrWhiteSpace($reason)) { 'Nicht angegeben' } else { $reason }
                    Write-GovernanceCounterLine -Indent 1 -Item @(
                        "Erwartete Beziehungen: $expected"
                        "Verifizierte Beziehungen: $verified"
                        "Weiterhin ausstehend: $remainingRequests"
                    )
                    Write-Log -Indent 1 -Wrap -WrapIndent 7 -Message "Grund: $pendingReason"
                }
                'Skipped' {
                    Write-Log -Indent 1 -Message 'Keine Änderung durchgeführt.'
                }
                'Failed' {
                    $failure = Protect-SensitiveText -Value (
                        [string] (Get-SafeProperty -InputObject $item -Name 'Error' -Default 'Unbekannter Fehler.')
                    )
                    Write-Log -Indent 1 -Wrap -WrapIndent 7 -Message "Fehler: $failure"
                }
            }

            if ($index -lt $sectionItems.Count - 1) {
                Write-Log -Message ''
            }
        }
    }
}

function Get-GovernanceToolkitMenuOperation {
    <#
    .SYNOPSIS
    Liefert die deklarative Zielstruktur des sichtbaren Governance-Toolkits mit Verfügbarkeit und Handler-Metadaten.

    .DESCRIPTION
    Diese rein lokale Definitionsfunktion beschreibt ausschließlich die sichtbaren Menüoperationen [1] bis [7].
    Verfügbare Einträge besitzen den Namen des fokussierten Skripts; geplante Einträge bleiben ohne Handler, bis ihr
    finaler Funktionsumfang auditiert, implementiert und validiert wurde. ShortName ist die kurze deutsche Bezeichnung
    des kompakten Hauptmenüs; Name und Description bleiben die vollständigen Angaben der Hilfeanzeige. Sie ruft weder
    AzureApiEngine noch Microsoft Graph auf und ist unabhängig von den weiterhin unterstützten historischen direkten
    -Action-Werten.

    .PARAMETER Number
    Optionale sichtbare Menünummer von 1 bis 7. Ohne Angabe werden alle Einträge in ihrer Zielreihenfolge ausgegeben.

    .OUTPUTS
    PSCustomObject mit Number, Section, Name, ShortName, Description, TargetDescription, Availability, ScriptName und
    Handler.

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
            ShortName         = 'Member onboarden'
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
            ShortName         = 'Templates anzeigen'
            Description       = @(
                'Alle Governance Policy Templates im Master anzeigen, einschließlich'
                'verwalteter, nicht nachverfolgter und System-Templates'
            )
            TargetDescription = 'Alle Governance Policy Templates im Master anzeigen, einschließlich verwalteter, nicht nachverfolgter und System-Templates'
            Availability      = 'Available'
            ScriptName        = 'Get-GovernanceTemplate.ps1'
            Handler           = 'Invoke-GovernanceToolkitSelection'
        }
        [pscustomobject]@{
            Number            = '3'
            Section           = 'ERMITTLUNG'
            Name              = 'Get-GovernanceRelationship'
            ShortName         = 'Beziehungen anzeigen'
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
            ShortName         = 'Beziehungen vergleichen'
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
            ShortName         = 'Beziehungen aktualisieren'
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
            ShortName         = 'Verwaiste/leere Beziehungen beenden'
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
            ShortName         = 'Beziehungen gezielt beenden'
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
    Zeigt das kompakte Hauptmenü des Governance Relationship Toolkits mit aktiven und geplanten Operationen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion rendert die deklarativen Zieloperationen [1] bis [7] aus
    Get-GovernanceToolkitMenuOperation in kompakter Form: je Kategorie eine Überschrift und je Operation eine Zeile mit
    Nummer und kurzer deutscher Bezeichnung, danach [Q] Beenden und [?] Hilfe. [1] bis [6] sind verfügbar; [7] wird mit
    "In Vorbereitung" markiert. Die vollständigen Funktionsnamen und Beschreibungen zeigt Show-GovernanceToolkitHelp.
    Historische direkte -Action-Werte bleiben bewusst unsichtbar. Die Funktion hat keinen Bezug zu Master001 oder einem
    Member-Tenant, ruft weder AzureApiEngine noch Microsoft Graph auf und trifft keine Routingentscheidung.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die Menüzeilen ausschließlich über Write-Log.

    .NOTES
    AzureApiEngine erscheint bewusst nicht als Menüeintrag; das Menü bildet ausschließlich fachliche Operationen ab.
    #>
    param()

    $currentSection = ''

    foreach ($operation in @(Get-GovernanceToolkitMenuOperation)) {
        if ([string] $operation.Section -ne $currentSection) {
            $currentSection = [string] $operation.Section
            Write-Log -Message ''
            Write-GovernanceMenuLine -Text $currentSection -Color 'Cyan'
        }

        $entryText = "[$($operation.Number)] $($operation.ShortName)"

        if ([string] $operation.Availability -eq 'Planned') {
            $segments = @(
                New-ConsoleSegment -Text $entryText
                New-ConsoleSegment -Text ' (In Vorbereitung)' -Color 'DarkYellow'
            )
            Write-Log -Message "$entryText (In Vorbereitung)" -ConsoleLine $segments
        }
        else {
            Write-GovernanceMenuLine -Text $entryText
        }
    }

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text '[Q] Beenden | [?] Hilfe'
    Write-Log -Message ''
}

function Show-GovernanceToolkitHelp {
    <#
    .SYNOPSIS
    Zeigt die Hilfe des Hauptmenüs mit den vollständigen Funktionsnamen und Beschreibungen aller Operationen.

    .DESCRIPTION
    Diese reine Präsentationsfunktion wird aus der Menüauswahl mit [?] aufgerufen. Sie gliedert die Operationen [1] bis
    [7] nach den Menükategorien und zeigt je Operation den ursprünglichen Funktionsnamen und alle Beschreibungszeilen
    aus Get-GovernanceToolkitMenuOperation. Geplante Operationen tragen den Hinweis "Status: In Vorbereitung". Zusätzlich
    nennt sie die Ausgabedetails-Aktion [D] des Abschlussblocks, die ausschließlich operative Ergebnisse anzeigt und
    keine technische Fehlerdiagnose ist. Die Funktion ruft weder Microsoft Graph noch ein fokussiertes Skript auf und
    verändert keinen Zustand.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die Hilfezeilen ausschließlich über Write-Log.

    .NOTES
    Die Hilfe ersetzt das Hauptmenü nicht; der Operator wählt anschließend an derselben Eingabeaufforderung weiter.
    #>
    param()

    $currentSection = ''
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text 'HILFE' -Color 'Cyan'
    Write-GovernanceMenuLine -Text '-----' -Color 'DarkGray'

    foreach ($operation in @(Get-GovernanceToolkitMenuOperation)) {
        if ([string] $operation.Section -ne $currentSection) {
            $currentSection = [string] $operation.Section
            Write-Log -Message ''
            Write-GovernanceMenuLine -Text $currentSection -Color 'Cyan'
        }

        Write-GovernanceMenuLine -Text "[$($operation.Number)] $($operation.Name)"

        foreach ($descriptionLine in @($operation.Description)) {
            Write-GovernanceMenuLine -Text "    $descriptionLine" -Color 'DarkGray' -Wrap
        }

        if ([string] $operation.Availability -eq 'Planned') {
            Write-GovernanceMenuLine -Text '    Status: In Vorbereitung' -Color 'DarkYellow'
        }
    }

    # Die Ausgabedetails-Aktion gehört zum Abschlussblock und wird deshalb nur dort angeboten.
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text 'NACH EINER OPERATION' -Color 'Cyan'
    Write-GovernanceMenuLine -Text '[D] Ausgabedetails' -Color 'DarkGray'
    Write-GovernanceMenuLine -Text '    Operative Details der abgeschlossenen Operation [1] bis [6] anzeigen; [Z] kehrt zur Zusammenfassung zurück, [H] zum Hauptmenü.' -Color 'DarkGray' -Wrap

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text '[Q] Toolkit beenden'
    Write-Log -Message ''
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

    $title = 'FUNKTION IN VORBEREITUNG'
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text "Funktion: $([string] $Operation.Name)" -Wrap
    Write-GovernanceMenuLine -Text "Ziel:     $([string] $Operation.TargetDescription)" -Wrap
    Write-GovernanceMenuLine -Text 'Die ausgewählte Funktion ist im Zielmenü bereits vorgesehen, wurde aber noch nicht auf ihren endgültigen, eigenständigen Funktionsumfang umgestellt.' -Wrap
    Write-GovernanceMenuLine -Text 'Es wurden keine Änderungen in Microsoft Entra vorgenommen.' -Wrap
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text '[H] Hauptmenü'

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-Log -Symbol Wait -Message 'Auswahl:'
        $rawAnswer = $ui.ReadLine()
        $answer = if ($null -eq $rawAnswer) { '' } else { ([string] $rawAnswer).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return
        }

        Write-Log -Level WARN -Message 'Bitte [H] eingeben, um zum Hauptmenü zurückzukehren.'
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
    Meldung und fragt nur den Auswahlprompt erneut. Die Eingabe ? zeigt die Hilfe mit den vollständigen Funktionsnamen und
    Beschreibungen und fragt danach erneut, ohne die Auswahl zu beenden. Dadurch bleibt die bereits authentifizierte
    Master-Sitzung bestehen. In einem nicht interaktiven Aufruf ohne -Action bleibt dagegen der frühere
    Pflichtparameterfehler erhalten.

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
            Prompt        = 'Auswahl'
            ParameterName = 'Action'
            AllowEmpty    = $true
            HostUi        = $HostUi
        }
        $selection = Read-GovernanceOperatorInput @inputParameters
        $normalized = ([string] $selection).Trim().ToUpperInvariant()

        if ($normalized -eq '?') {
            Show-GovernanceToolkitHelp
            continue
        }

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
        '[1] Nur aktive Beziehungen'
        '[2] Nur beendete Beziehungen'
        '[3] Alle Beziehungen'
        '[H] Zurück zum Hauptmenü'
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
    Liest den sichtbaren Beziehungsumfang Alle Beziehungen im Master, nur konfigurierte Member, genau ein Member oder Zurück.

    .DESCRIPTION
    Diese rein interaktive Präsentationsfunktion gehört zur finalen sichtbaren Menüoperation [3]. Sie liest ausschließlich
    eine lokale Auswahl, wobei leere Eingabe Alle Beziehungen im Master bedeutet. Das entspricht der vollständigen
    GET-Sicht auf den Master; die Konfiguration bleibt der Verwaltungsumfang und filtert die Anzeige nicht. Geplante
    Businesslogik, Member-Anmeldung und Microsoft Graph werden nicht aufgerufen. H liefert $null und lässt den Menüablauf
    ohne Fachoperation zum Hauptmenü zurückkehren.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. AllInMaster, ConfiguredMembers, OneMember oder $null für H.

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
        '[1] Alle Beziehungen im Master (Standard)'
        '[2] Nur Beziehungen konfigurierter Member'
        '[3] Einen konfigurierten Member auswählen'
        '[H] Zurück'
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
            '1' { return 'AllInMaster' }
            '2' { return 'ConfiguredMembers' }
            '3' { return 'OneMember' }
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
        '[1] Alle konfigurierten Member bewerten'
        '[2] Einen bestimmten onboardeten Member auswählen'
        '[H] Zurück zum Hauptmenü'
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
        '[1] Alle onboardeten Member mit Handlungsbedarf'
        '[2] Einen bestimmten onboardeten Member auswählen'
        '[H] Zurück zum Hauptmenü'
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
    einem Abschlussblock oder einem vorgelagerten Untermenü mit H zurückkehrt. Sie schreibt die zweizeilige Überschrift
    HAUPTMENÜ mit Unterstreichung, wiederholt weder den authentifizierten Sitzungsheader noch irgendeine Graph- oder
    Geschäftsinformation, verändert keinen Zustand und ruft Microsoft Graph nicht auf.

    .OUTPUTS
    Kein Rückgabewert. Schreibt die Hauptmenü-Überschrift über Write-Log.

    .NOTES
    Beim initialen Anzeigen des Hauptmenüs wird die Funktion nicht aufgerufen.
    #>
    param()

    $title = 'HAUPTMENÜ'
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
}

function Get-GovernanceCompletionOutcome {
    <#
    .SYNOPSIS
    Leitet aus den bereits aggregierten Abschlusszählern genau eine deutsche Ergebnisbezeichnung ab.

    .DESCRIPTION
    Diese rein lokale Präsentationsfunktion liest ausschließlich die vom Launcher bereitgestellten Zähler und
    Ergebniszustände. Sie erzeugt keine neuen Fachzustände, ruft Microsoft Graph nicht auf und verändert keine
    Ergebnisobjekte. Die Rangfolge lautet Fehlgeschlagen, Blockiert, Teilweise erfolgreich, Genehmigung ausstehend,
    Übersprungen, Keine Änderungen erforderlich und Erfolgreich. Ein gemischter Lauf mit mindestens einem
    fehlgeschlagenen und mindestens einem erfolgreichen Member gilt als Teilweise erfolgreich und niemals als
    vollständiger Fehlschlag. Nullzähler allein begründen keinen Erfolg.

    .PARAMETER Metric
    Neutrale Abschlusszähler aus Get-GovernanceCompletionMetric.

    .PARAMETER Vocabulary
    Optionale Zuordnung der neutralen Ergebnisse auf operationsspezifische deutsche Bezeichnungen. Fehlende Schlüssel
    verwenden die Standardbezeichnung.

    .OUTPUTS
    System.String. Genau eine deutsche Ergebnisbezeichnung.

    .NOTES
    Die Funktion kennt keine Fachlogik; sie interpretiert ausschließlich die übergebenen Zähler.
    #>
    param(
        [Parameter(Mandatory)]
        [hashtable] $Metric,

        [AllowNull()]
        [hashtable] $Vocabulary = $null
    )

    $defaultVocabulary = @{
        Failed   = 'Fehlgeschlagen'
        Blocked  = 'Blockiert'
        Partial  = 'Teilweise erfolgreich'
        Pending  = 'Genehmigung ausstehend'
        Skipped  = 'Übersprungen'
        NoAction = 'Keine Änderungen erforderlich'
        Success  = 'Erfolgreich'
        Empty    = 'Keine Ergebnisse'
    }

    # Operationsspezifische Bezeichnungen überlagern die Standardbezeichnung, ohne neue Fachzustände zu erzeugen.
    if ($null -ne $Vocabulary) {
        foreach ($vocabularyKey in @($Vocabulary.Keys)) {
            $defaultVocabulary[[string] $vocabularyKey] = [string] $Vocabulary[$vocabularyKey]
        }
    }

    $failed = [int] (Get-SafeProperty -InputObject $Metric -Name 'Failed' -Default 0)
    $blocked = [int] (Get-SafeProperty -InputObject $Metric -Name 'Blocked' -Default 0)
    $partial = [int] (Get-SafeProperty -InputObject $Metric -Name 'Partial' -Default 0)
    $pending = [int] (Get-SafeProperty -InputObject $Metric -Name 'Pending' -Default 0)
    $skipped = [int] (Get-SafeProperty -InputObject $Metric -Name 'Skipped' -Default 0)
    $succeeded = [int] (Get-SafeProperty -InputObject $Metric -Name 'Succeeded' -Default 0)
    $noAction = [int] (Get-SafeProperty -InputObject $Metric -Name 'NoAction' -Default 0)
    $found = [int] (Get-SafeProperty -InputObject $Metric -Name 'Found' -Default 0)

    # Ein gemischter Lauf mit Erfolg und Fehler ist teilweise erfolgreich, kein vollständiger Fehlschlag.
    if ($failed -gt 0) {
        if ($succeeded -gt 0 -or $noAction -gt 0 -or $partial -gt 0) {
            return [string] $defaultVocabulary['Partial']
        }

        return [string] $defaultVocabulary['Failed']
    }

    if ($blocked -gt 0) {
        if ($succeeded -gt 0 -or $partial -gt 0) {
            return [string] $defaultVocabulary['Partial']
        }

        return [string] $defaultVocabulary['Blocked']
    }

    if ($partial -gt 0) {
        return [string] $defaultVocabulary['Partial']
    }

    if ($pending -gt 0) {
        return [string] $defaultVocabulary['Pending']
    }

    if ($skipped -gt 0) {
        if ($succeeded -gt 0) {
            return [string] $defaultVocabulary['Partial']
        }

        return [string] $defaultVocabulary['Skipped']
    }

    if ($found -eq 0 -and $succeeded -eq 0 -and $noAction -eq 0) {
        return [string] $defaultVocabulary['Empty']
    }

    if ($noAction -gt 0 -and $succeeded -eq 0) {
        return [string] $defaultVocabulary['NoAction']
    }

    return [string] $defaultVocabulary['Success']
}

function Format-GovernanceCompletionSummaryItem {
    <#
    .SYNOPSIS
    Erzeugt einen Abschlusszähler mit optionaler Ausblendung bei Null.

    .DESCRIPTION
    Diese reine Hilfsfunktion baut die von Show-GovernanceOperationCompletion erwarteten Präsentationseinträge. Sie
    kennzeichnet reine Zusatzangaben als optional, damit Nullwerte keine Konsolenzeile belegen, und lässt Pflichtangaben
    unabhängig vom Wert sichtbar. Sie ruft Microsoft Graph nicht auf und verändert keine Ergebnisobjekte.

    .PARAMETER Label
    Deutsche Bezeichnung des Zählers.

    .PARAMETER Count
    Ganzzahliger Wert des Zählers.

    .PARAMETER Optional
    Blendet den Zähler bei Wert 0 aus.

    .OUTPUTS
    PSCustomObject mit Label, Count und Optional.

    .NOTES
    Die Funktion berechnet keine Zähler; sie formatiert ausschließlich bereits ermittelte Werte.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Label,

        [Parameter(Mandatory)]
        [int] $Count,

        [switch] $Optional
    )

    return [pscustomobject]@{
        Label    = $Label
        Count    = $Count
        Optional = [bool] $Optional
    }
}

function Get-GovernanceTemplateDeploymentCandidate {
    <#
    .SYNOPSIS
    Ermittelt aus dem vollständigen Template-Inventar die auswählbaren und die nicht auswählbaren Einträge.

    .DESCRIPTION
    Diese rein lokale Auswahlfunktion gehört ausschließlich zur sichtbaren Option [2] und bereitet den späteren
    Bereitstellungsablauf vor. Sie liest ausschließlich das bereits vollständig gelesene Inventar und ruft weder
    Microsoft Graph auf noch authentifiziert sie einen Member. Auswählbar sind ausschließlich Einträge mit
    TemplateManagementState UntrackedTemplate, gültiger Template-ID, lesbarer Version und verfügbaren Rollen- und
    Anwendungszuweisungen. Alle übrigen Einträge werden nicht stillschweigend entfernt, sondern mit einem knappen Grund
    als nicht auswählbar ausgewiesen. Die Reihenfolge des Inventars bleibt erhalten; die Nummerierung erfolgt erst in
    der Darstellung. Die Funktion verändert kein Inventarobjekt.

    .PARAMETER Template
    Das vollständige Template-Inventar aus Get-GovernanceTemplateInventory beziehungsweise die Ausgabe von
    Get-GovernanceTemplate.ps1 mit -TemplateScope All.

    .OUTPUTS
    PSCustomObject mit Selectable, Unavailable und TotalCount. Jeder Eintrag trägt Template, TemplateId, DisplayName,
    Version, TemplateManagementState, RoleCount, ApplicationCount und Reason.

    .NOTES
    Die Template-Klassifikation und die Namenskonvention bleiben unverändert. Ein ManagedTemplate wird hier bewusst nicht
    angeboten, weil seine Bereitstellung weiterhin dem bestehenden Toolkit-Verhalten folgt.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Template = @()
    )

    $selectable = [System.Collections.Generic.List[object]]::new()
    $unavailable = [System.Collections.Generic.List[object]]::new()
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($entry in @($Template | Where-Object { $null -ne $_ })) {
        $templateId = ([string] (Get-SafeProperty -InputObject $entry -Name 'Id')).Trim()
        $displayName = [string] (Get-SafeProperty -InputObject $entry -Name 'DisplayName')
        $state = [string] (Get-SafeProperty -InputObject $entry -Name 'TemplateManagementState')
        $version = Get-SafeProperty -InputObject $entry -Name 'Version'
        $roleCount = [int] (Get-SafeProperty -InputObject $entry -Name 'RoleCount' -Default 0)
        $applicationCount = [int] (Get-SafeProperty -InputObject $entry -Name 'ApplicationCount' -Default 0)
        $roleAvailable = [bool] (Get-SafeProperty -InputObject $entry -Name 'RoleAssignmentsAvailable' -Default $false)
        $applicationAvailable = [bool] (
            Get-SafeProperty -InputObject $entry -Name 'ApplicationAssignmentsAvailable' -Default $false
        )
        $reason = ''

        # Die Reihenfolge der Prüfungen folgt der fachlichen Sicherheit: Klassifikation, Identität, Version, Zuweisungen.
        if ($state -ne 'UntrackedTemplate') {
            $reason = switch ($state) {
                'ManagedTemplate' { 'Verwaltetes Template; Bereitstellung folgt dem bestehenden Toolkit-Verhalten.' }
                'DefaultTemplate' { 'Systemvorlage; nicht bereitstellbar.' }
                'MalformedManagedTemplate' { 'Fehlerhafte Template-Daten; keine gültige Template-ID.' }
                'UnknownTemplateData' { 'Unbekannte Template-Daten; keine gültige Template-ID.' }
                default { 'Template-Zustand ist nicht bereitstellbar.' }
            }
        }
        elseif ([string]::IsNullOrWhiteSpace($templateId) -or $templateId -notmatch $script:SafeIdPattern) {
            $reason = 'Keine gültige Template-ID.'
        }
        elseif (-not $seenIds.Add($templateId)) {
            $reason = 'Doppelte Template-ID im Inventar; die Identität ist nicht eindeutig.'
        }
        elseif ($null -eq $version) {
            $reason = 'Version ist nicht lesbar.'
        }
        elseif (-not $roleAvailable -or -not $applicationAvailable) {
            $reason = 'Rollen- oder Anwendungszuweisungen sind nicht verfügbar.'
        }

        $candidate = [pscustomobject]@{
            Template                = $entry
            TemplateId              = $templateId
            DisplayName             = $displayName
            Version                 = $version
            TemplateManagementState = $state
            RoleCount               = $roleCount
            ApplicationCount        = $applicationCount
            Reason                  = $reason
        }

        if ([string]::IsNullOrWhiteSpace($reason)) {
            $selectable.Add($candidate)
        }
        else {
            $unavailable.Add($candidate)
        }
    }

    return [pscustomobject]@{
        Selectable   = [object[]] $selectable.ToArray()
        Unavailable  = [object[]] $unavailable.ToArray()
        TotalCount   = @($Template | Where-Object { $null -ne $_ }).Count
    }
}

function Write-GovernanceTemplateDeploymentContent {
    <#
    .SYNOPSIS
    Zeigt Rollen, Gruppen, Anwendungen und Berechtigungen eines auswählbaren Templates kompakt unter seiner Zeile.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie liest ausschließlich die bereits
    vollständig geladenen Zuweisungssammlungen des Inventareintrags und ruft weder Microsoft Graph auf noch verändert sie
    ein Objekt. Angezeigt werden ausschließlich menschenlesbare Namen: Rollenname, Gruppenname, Anwendungsname und
    Berechtigungsname. Technische IDs bleiben den Ausgabedetails vorbehalten. Eine leere Sammlung erscheint als "Keine",
    eine nicht gelieferte oder ungültige Sammlung als "Nicht verfügbar"; beides wird nie verwechselt. Berechtigungen
    erscheinen je Anwendung gruppiert und werden innerhalb einer Anwendung dedupliziert. Ist kein Berechtigungsname
    verfügbar, erscheint ein knapper Hinweis statt einer erfundenen Bezeichnung.

    .PARAMETER Template
    Der Inventareintrag aus Get-GovernanceTemplateInventory beziehungsweise das Template-Objekt des Auswahlkandidaten.

    .PARAMETER Indent
    Anzahl der führenden Leerzeichen der ersten Ebene. Die Auswahl zeigt vier Leerzeichen, der Bereitstellungsplan
    beginnt ohne Einrückung; die relativen Einrückungen der Folgezeilen bleiben in beiden Fällen gleich.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Es entsteht kein zweiter Zuweisungsparser; die vorhandenen Helfer Get-SafeArray, Get-SafeProperty und
    Get-GovernanceTemplateAssignmentValue bleiben die einzigen Lesewege.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template,

        [ValidateRange(0, 8)]
        [int] $Indent = 4
    )

    # Die erste Ebene wird über -Indent gesteuert; die relativen Einrückungen der Folgezeilen bleiben unverändert.
    $lead = ' ' * $Indent
    $roleAssignments = @(Get-SafeArray -InputObject $Template -Name 'delegatedAdministrationRoleAssignments')
    $applicationAssignments = @(Get-SafeArray -InputObject $Template -Name 'multiTenantApplicationsToProvision')
    $roleAvailableValue = Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsAvailable'
    $roleAvailable = if ($null -eq $roleAvailableValue) { $true } else { [bool] $roleAvailableValue }
    $applicationAvailableValue = Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsAvailable'
    $applicationAvailable = if ($null -eq $applicationAvailableValue) { $true } else { [bool] $applicationAvailableValue }

    # Rollen: je Zuweisung der Rollenname und, wenn vorhanden, der zugehörige Gruppenname.
    if (-not $roleAvailable) {
        Write-GovernanceMenuLine -Text "${lead}Rollen: Nicht verfügbar"
    }
    elseif ($roleAssignments.Count -eq 0) {
        Write-GovernanceMenuLine -Text "${lead}Rollen: Keine"
    }
    else {
        $roleEntries = [System.Collections.Generic.List[object]]::new()

        foreach ($assignment in $roleAssignments) {
            $groupName = [string] (
                Get-GovernanceTemplateAssignmentValue -InputObject $assignment -Name @('groupDisplayName', 'groupName')
            )

            if ([string]::IsNullOrWhiteSpace($groupName)) {
                $group = Get-SafeProperty -InputObject $assignment -Name 'group'
                $groupName = [string] (
                    Get-GovernanceTemplateAssignmentValue -InputObject $group -Name @('displayName', 'name')
                )
            }

            $roleTemplates = @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')

            if ($roleTemplates.Count -eq 0) {
                $roleEntries.Add([pscustomobject]@{
                        RoleName  = 'Nicht verfügbar'
                        GroupName = $groupName
                    })
                continue
            }

            foreach ($roleTemplate in $roleTemplates) {
                $roleName = [string] (
                    Get-GovernanceTemplateAssignmentValue -InputObject $roleTemplate -Name @('name', 'displayName', 'roleDisplayName')
                )

                if ([string]::IsNullOrWhiteSpace($roleName)) {
                    $roleName = 'Nicht verfügbar'
                }

                $roleEntries.Add([pscustomobject]@{
                        RoleName  = $roleName
                        GroupName = $groupName
                    })
            }
        }

        if ($roleEntries.Count -eq 1) {
            Write-GovernanceMenuLine -Text "${lead}Rolle: $($roleEntries[0].RoleName)" -Wrap

            if (-not [string]::IsNullOrWhiteSpace([string] $roleEntries[0].GroupName)) {
                Write-GovernanceMenuLine -Text "${lead}Gruppe: $($roleEntries[0].GroupName)" -Wrap
            }
        }
        else {
            Write-GovernanceMenuLine -Text "${lead}Rollen:"

            foreach ($roleEntry in $roleEntries) {
                Write-GovernanceMenuLine -Text "$lead  $($roleEntry.RoleName)" -Wrap

                if (-not [string]::IsNullOrWhiteSpace([string] $roleEntry.GroupName)) {
                    Write-GovernanceMenuLine -Text "$lead    Gruppe: $($roleEntry.GroupName)" -Wrap
                }
            }
        }
    }

    # Anwendungen: je Anwendung der Anzeigename und die zugehörigen Berechtigungsnamen.
    if (-not $applicationAvailable) {
        Write-GovernanceMenuLine -Text "${lead}Anwendungen: Nicht verfügbar"
        return
    }

    if ($applicationAssignments.Count -eq 0) {
        Write-GovernanceMenuLine -Text "${lead}Anwendungen: Keine"
        return
    }

    $applicationEntries = [System.Collections.Generic.List[object]]::new()

    foreach ($assignment in $applicationAssignments) {
        $applicationName = [string] (
            Get-GovernanceTemplateAssignmentValue -InputObject $assignment -Name @('displayName', 'name', 'applicationDisplayName')
        )

        if ([string]::IsNullOrWhiteSpace($applicationName)) {
            $applicationName = 'Nicht verfügbar'
        }

        # Berechtigungen je Anwendung sammeln und innerhalb dieser Anwendung deduplizieren.
        $permissionNames = [System.Collections.Generic.List[string]]::new()
        $seenPermissionNames = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::OrdinalIgnoreCase
        )
        $unavailablePermissionCount = 0

        foreach ($resource in @(Get-SafeArray -InputObject $assignment -Name 'requiredResourceAccesses')) {
            foreach ($permission in @(Get-SafeArray -InputObject $resource -Name 'permissions')) {
                $permissionName = [string] (
                    Get-GovernanceTemplateAssignmentValue -InputObject $permission -Name @('name', 'displayName', 'value')
                )

                if ([string]::IsNullOrWhiteSpace($permissionName)) {
                    $unavailablePermissionCount++
                    continue
                }

                if ($seenPermissionNames.Add($permissionName)) {
                    $permissionNames.Add($permissionName)
                }
            }
        }

        $applicationEntries.Add([pscustomobject]@{
                ApplicationName          = $applicationName
                PermissionNames          = [string[]] $permissionNames.ToArray()
                UnavailablePermissionCount = $unavailablePermissionCount
            })
    }

    if ($applicationEntries.Count -eq 1) {
        Write-GovernanceMenuLine -Text "${lead}Anwendung: $($applicationEntries[0].ApplicationName)" -Wrap
    }
    else {
        Write-GovernanceMenuLine -Text "${lead}Anwendungen:"

        foreach ($applicationEntry in $applicationEntries) {
            Write-GovernanceMenuLine -Text "$lead  $($applicationEntry.ApplicationName)" -Wrap
        }
    }

    # Berechtigungen werden je Anwendung gruppiert ausgegeben; bei mehreren Anwendungen unter der jeweiligen Anwendung.
    foreach ($applicationEntry in $applicationEntries) {
        $permissionNames = @($applicationEntry.PermissionNames)

        if ($permissionNames.Count -eq 0 -and [int] $applicationEntry.UnavailablePermissionCount -eq 0) {
            continue
        }

        if ($applicationEntries.Count -eq 1) {
            Write-GovernanceMenuLine -Text "${lead}Berechtigungen:"
        }
        else {
            Write-GovernanceMenuLine -Text "$lead  Berechtigungen ($($applicationEntry.ApplicationName)):"
        }

        foreach ($permissionName in $permissionNames) {
            if ($applicationEntries.Count -eq 1) {
                Write-GovernanceMenuLine -Text "$lead  $permissionName" -Wrap
            }
            else {
                Write-GovernanceMenuLine -Text "$lead    $permissionName" -Wrap
            }
        }

        if ([int] $applicationEntry.UnavailablePermissionCount -gt 0) {
            $unavailableText = (
                "$($applicationEntry.UnavailablePermissionCount) Berechtigung(en) ohne lesbaren Namen"
            )

            if ($applicationEntries.Count -eq 1) {
                Write-GovernanceMenuLine -Text "$lead  $unavailableText" -Wrap
            }
            else {
                Write-GovernanceMenuLine -Text "$lead    $unavailableText" -Wrap
            }
        }
    }
}

function Write-GovernanceTemplateDeploymentSelection {
    <#
    .SYNOPSIS
    Zeigt die nummerierte Auswahl nicht nachverfolgter Templates und die nicht auswählbaren Einträge.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich bereits
    ermittelte Auswahlkandidaten und verändert kein Inventarobjekt. Auswählbare Einträge erhalten fortlaufende Nummern;
    nicht auswählbare Einträge erscheinen ohne Nummer mit einem knappen Grund. Die normale Inventarliste der Option [2]
    bleibt unnummeriert und unverändert. Es erfolgt kein Graph-Aufruf.

    .PARAMETER Candidate
    Ergebnis aus Get-GovernanceTemplateDeploymentCandidate.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Nummerierung ist ausschließlich Darstellung; die Auswahl wird immer über die exakte Template-ID aufgelöst.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    $selectable = @(Get-SafeArray -InputObject $Candidate -Name 'Selectable')
    $unavailable = @(Get-SafeArray -InputObject $Candidate -Name 'Unavailable')
    $title = 'TEMPLATE BEREITSTELLEN'

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'

    if ($selectable.Count -eq 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'Keine bereitstellbaren nicht nachverfolgten Templates im Inventar.' -Wrap
    }
    else {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'NICHT NACHVERFOLGTE TEMPLATES'

        # Die Namensspalte wird an der längsten vorhandenen Anzeige ausgerichtet, damit die Version bündig steht.
        $nameWidth = 0

        foreach ($entry in $selectable) {
            $nameWidth = [Math]::Max($nameWidth, ([string] $entry.DisplayName).Length)
        }

        for ($index = 0; $index -lt $selectable.Count; $index++) {
            $entry = $selectable[$index]
            $versionText = if ($null -eq $entry.Version) { 'Version unbekannt' } else { "v$($entry.Version)" }
            $paddedName = ([string] $entry.DisplayName).PadRight($nameWidth)

            # Zwischen zwei Templates steht genau eine Leerzeile; innerhalb eines Eintrags entsteht keine.
            if ($index -gt 0) {
                Write-Log -Message ''
            }

            Write-GovernanceMenuLine -Text "[$($index + 1)] $paddedName | $versionText" -Wrap

            # Der Inhalt des Templates erscheint direkt unter seiner Zeile, damit der Operator vor der Auswahl sieht,
            # welche Rollen, Gruppen, Anwendungen und Berechtigungen das Template tatsächlich enthält.
            $contentTemplate = Get-SafeProperty -InputObject $entry -Name 'Template'

            if ($null -ne $contentTemplate) {
                Write-GovernanceTemplateDeploymentContent -Template $contentTemplate
            }
        }
    }

    # Der Auswahlbildschirm dient ausschließlich der Bereitstellung nicht nachverfolgter Templates. Verwaltete Templates
    # und die Systemvorlage gehören nicht zum Zweck dieses Ablaufs und erscheinen deshalb nicht unter NICHT AUSWÄHLBAR.
    # Nur ein tatsächlich nicht nachverfolgbares UntrackedTemplate wird dort mit seinem echten Grund genannt.
    $blockedUntracked = @(
        $unavailable |
            Where-Object {
                [string] (Get-SafeProperty -InputObject $_ -Name 'TemplateManagementState') -eq 'UntrackedTemplate'
            }
    )

    if ($blockedUntracked.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'NICHT AUSWÄHLBAR'

        foreach ($entry in $blockedUntracked) {
            $label = if ([string]::IsNullOrWhiteSpace([string] $entry.DisplayName)) {
                [string] $entry.TemplateId
            }
            else {
                [string] $entry.DisplayName
            }

            if ([string]::IsNullOrWhiteSpace($label)) {
                $label = 'Template ohne lesbaren Namen'
            }

            Write-GovernanceMenuLine -Text "$label | $($entry.Reason)" -Wrap
        }
    }

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text '[H] Zurück'
}

function Read-GovernanceTemplateDeploymentSelection {
    <#
    .SYNOPSIS
    Liest die Nummer eines bereitstellbaren Templates und löst sie über die exakte Template-ID auf.

    .DESCRIPTION
    Diese reine Konsolenfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie liest ausschließlich die
    bereits ermittelten Auswahlkandidaten, fragt eine Nummer ab und gibt den zugehörigen Kandidaten zurück. Die Auswahl
    wird nie über den Anzeigenamen aufgelöst, weil Template-Namen nicht eindeutig sein müssen. H und eine leere Eingabe
    beenden die Auswahl ohne Ergebnis; ungültige Nummern werden mit einer knappen Warnung wiederholt. Es erfolgt kein
    Graph-Aufruf und keine Authentifizierung.

    .PARAMETER Candidate
    Ergebnis aus Get-GovernanceTemplateDeploymentCandidate.

    .PARAMETER HostUi
    Optionale Host-UI für deterministische Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Decision (Selected, Back, MainMenu) und Selection. Bei Decision Back oder MainMenu ist Selection
    $null. MainMenu kennzeichnet die ausdrückliche Rückkehr ins Hauptmenü; Back die leere Eingabe ohne Auswahl.

    .NOTES
    Die Nummerierung entspricht genau der Reihenfolge in Write-GovernanceTemplateDeploymentSelection. H und die leere
    Eingabe werden getrennt gemeldet, weil nur H das Hauptmenü unmittelbar freigibt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $selectable = @(Get-SafeArray -InputObject $Candidate -Name 'Selectable')
    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-Log -Symbol Wait -Message 'Template auswählen:'
        $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

        if ([string]::IsNullOrWhiteSpace($answer)) {
            # Eine leere Eingabe wählt bewusst kein Template aus und beendet die Auswahl ohne Ergebnis.
            return [pscustomobject]@{ Decision = 'Back'; Selection = $null }
        }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            # H ist die ausdrückliche Rückkehr ins Hauptmenü. Die Entscheidung wird getrennt von der leeren Eingabe
            # gemeldet, damit der Aufrufer den Abschlussblock der Option [2] überspringen kann.
            return [pscustomobject]@{ Decision = 'MainMenu'; Selection = $null }
        }

        $number = 0

        if (-not [int]::TryParse($answer, [ref] $number)) {
            Write-Log -Level WARN -Message (
                "Bitte eine Nummer zwischen 1 und $($selectable.Count) oder [H] eingeben."
            )
            continue
        }

        if ($number -lt 1 -or $number -gt $selectable.Count) {
            Write-Log -Level WARN -Message (
                "Bitte eine Nummer zwischen 1 und $($selectable.Count) oder [H] eingeben."
            )
            continue
        }

        return [pscustomobject]@{
            Decision  = 'Selected'
            Selection = $selectable[$number - 1]
        }
    }
}

function Show-GovernanceTemplateDeploymentSelection {
    <#
    .SYNOPSIS
    Führt die rein lesende Template-Auswahl der sichtbaren Option [2] bis zur Rückkehr ins Hauptmenü aus.

    .DESCRIPTION
    Diese Präsentationsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie verwendet ausschließlich das bereits
    vollständig gelesene Template-Inventar und ruft weder Microsoft Graph auf noch authentifiziert sie einen Member oder
    aktiviert eine PIM-Rolle. Die Auswahlschleife zeigt nummerierte nicht nachverfolgte Templates und löst eine gültige
    Nummer über die exakte Template-ID auf. Nach einer gültigen Auswahl folgt unmittelbar der Bereitstellungsumfang; es
    entsteht kein Zwischenbildschirm und keine zusätzliche Bestätigung. [H] kehrt zum Hauptmenü zurück. Es entsteht kein
    Bereitstellungsplan, kein Request und keine Beziehung.

    .PARAMETER Template
    Das bereits vollständig gelesene Template-Inventar der abgeschlossenen Option [2].

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember für die Zielauswahl.

    .PARAMETER TenantGroup
    Gruppen aus Get-TenantGroupList für die direkte Gruppenauswahl.

    .PARAMETER OnboardingCandidate
    Optionaler, bereits ermittelter Onboarding-Zustand. Fehlt er, werden alle Member als nicht verifiziert
    ausgeschlossen; es wird nie behauptet, ein Member sei onboardet.

    .PARAMETER Relationship
    Optionaler, bereits vollständig gelesener Master001-Beziehungsbestand für den autoritativen Onboarding-Zustand.

    .PARAMETER SessionContext
    Optionaler Toolkit-Sitzungskontext. Fehlt ein ausdrücklich übergebener Beziehungsbestand, wird dieser daraus bei
    Bedarf genau einmal gelesen und im Sitzungszwischenspeicher gehalten.

    .PARAMETER HostUi
    Optionale Host-UI für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. MainMenu, wenn der Operator in der Template-Auswahl oder im Bereitstellungsergebnis [H] gewählt hat;
    in allen anderen Fällen kein Rückgabewert.

    .NOTES
    Das Inventar wird genau einmal ausgewertet und zwischen den Bildschirmen im Arbeitsspeicher gehalten; es wird weder
    neu geladen noch aus Konsolentext rekonstruiert. Die Member-Bewertung entsteht genau einmal je Zielauswahl. Die
    Hauptmenü-Überschrift entsteht ausschließlich im aufrufenden Abschlussblock, damit kein zweiter Abschlussbildschirm
    erscheint. Das MainMenu-Signal der Template-Auswahl wird unverändert weitergereicht, damit [H] dort unmittelbar zum
    Hauptmenü führt und nicht erst den Abschlussblock der Option [2] zeigt.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Template = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $TenantGroup = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $OnboardingCandidate = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Relationship = $null,

        [AllowNull()]
        [object] $SessionContext = $null,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $candidate = Get-GovernanceTemplateDeploymentCandidate -Template @($Template)

    while ($true) {
        Write-GovernanceTemplateDeploymentSelection -Candidate $candidate
        $selection = Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $HostUi

        if ($selection.Decision -eq 'MainMenu') {
            # Der Operator hat in der Template-Auswahl [H] gewählt. Die Hauptmenü-Überschrift wird genau einmal
            # gezeigt; der Abschlussblock der Option [2] darf danach nicht erneut erscheinen. Das Signal wird deshalb
            # ausdrücklich an den Aufrufer zurückgegeben, statt die Auswahl ohne Ergebnis zu beenden.
            Show-GovernanceMainMenuSeparator
            return 'MainMenu'
        }

        if ($selection.Decision -ne 'Selected') {
            # Eine leere Eingabe beendet die Template-Auswahl ohne Ergebnis; der Abschlussblock der Option [2]
            # erscheint danach erneut.
            Show-GovernanceMainMenuSeparator
            return
        }

        # Nach einer gültigen Template-Auswahl folgt unmittelbar der Bereitstellungsumfang. Die gewählte
        # Template-Identität bleibt dabei unverändert und wird ausschließlich über die exakte Template-ID geführt.
        $targetParameters = @{
            Template            = $selection.Selection
            ConfiguredMember    = @($ConfiguredMember)
            TenantGroup         = @($TenantGroup)
            OnboardingCandidate = @($OnboardingCandidate)
            Relationship        = $Relationship
            SessionContext      = $SessionContext
            HostUi              = $HostUi
        }
        $targetOutcome = Show-GovernanceTemplateDeploymentTarget @targetParameters

        if ($targetOutcome -eq 'MainMenu') {
            # Der Operator hat im Bereitstellungsergebnis [H] gewählt. Die Hauptmenü-Überschrift wird genau einmal
            # gezeigt; der Abschlussblock der Option [2] darf danach nicht erneut erscheinen.
            Show-GovernanceMainMenuSeparator
            return 'MainMenu'
        }
    }
}

function Get-GovernanceTemplateDeploymentTenantGroup {
    <#
    .SYNOPSIS
    Liest die konfigurierten Tenant-Gruppen aus dem bereits geladenen Toolkit-Sitzungskontext.

    .DESCRIPTION
    Diese rein lokale Hilfsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie liest die Konfigurationsdatei
    genau einmal über den bestehenden Konfigurationsleser und bildet daraus die Gruppen über Get-TenantGroupList. Sie
    ruft Microsoft Graph nicht auf, authentifiziert keinen Member und verändert keine Datei. Fehlt der Sitzungskontext,
    liefert sie eine leere Liste; es wird keine Gruppe erfunden.

    .PARAMETER SessionContext
    Der persistente Toolkit-Kontext aus Get-GovernanceToolkitSessionContext.

    .OUTPUTS
    PSCustomObject je Gruppe mit Name, Prefix und Entries; Aufruf immer mit @(...).

    .NOTES
    Es entsteht kein zweiter Konfigurationsparser; die vorhandene Funktion Get-TenantGroupList bleibt die einzige Quelle.
    #>
    param(
        [AllowNull()]
        [object] $SessionContext = $null
    )

    if ($null -eq $SessionContext) {
        return @()
    }

    $configurationPath = [string] (Get-SafeProperty -InputObject $SessionContext -Name 'ConfigurationPath')
    $governingTenantFqdn = [string] (Get-SafeProperty -InputObject $SessionContext -Name 'GoverningTenantFqdn')

    if ([string]::IsNullOrWhiteSpace($configurationPath) -or [string]::IsNullOrWhiteSpace($governingTenantFqdn)) {
        return @()
    }

    try {
        $configurationParameters = @{
            ConfigurationPath   = $configurationPath
            GoverningTenantFqdn = $governingTenantFqdn
        }
        $configuration = Read-GovernanceConfiguration @configurationParameters
    }
    catch {
        Write-Log -Level WARN -Message (
            'Die Tenant-Gruppen konnten nicht aus der Konfiguration gelesen werden: ' +
            (Protect-SensitiveText -Value $_.Exception.Message)
        )
        return @()
    }

    return @(Get-TenantGroupList -Configuration $configuration)
}

function Get-GovernanceTenantGroupDisplayName {
    <#
    .SYNOPSIS
    Wandelt einen konfigurierten Tenant-Gruppennamen in eine kurze Operatorbezeichnung um.

    .DESCRIPTION
    Diese rein lokale Darstellungsfunktion entfernt ausschließlich das feste Präfix tenantGroup aus dem konfigurierten
    Gruppennamen. Sie erfindet keine Gruppen, liest keine Konfiguration und ruft Microsoft Graph nicht auf. Unbekannte
    Namen bleiben unverändert, damit keine Gruppe umbenannt oder geraten wird.

    .PARAMETER GroupName
    Der konfigurierte Gruppenname, etwa tenantGroupBank.

    .OUTPUTS
    System.String. Die kurze Bezeichnung, etwa Bank.

    .NOTES
    Die Zuordnung folgt ausschließlich dem vorhandenen Konfigurationsmodell in $script:TenantGroupPrefixes.
    #>
    param(
        [AllowEmptyString()]
        [string] $GroupName = ''
    )

    $trimmed = ([string] $GroupName).Trim()
    $prefix = 'tenantGroup'

    if ($trimmed.Length -gt $prefix.Length -and $trimmed.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $trimmed.Substring($prefix.Length)
    }

    return $trimmed
}

function Resolve-GovernanceTemplateDeploymentMemberIdentity {
    <#
    .SYNOPSIS
    Ergänzt fehlende Member-Tenant-IDs der konfigurierten Member über den vorhandenen Sitzungs-Cache.

    .DESCRIPTION
    Diese rein lesende Funktion gehört ausschließlich zur sichtbaren Option [2]. Sie verwendet ausschließlich den
    bestehenden Resolver Resolve-GovernanceTenantId und dessen sitzungsweiten Zwischenspeicher; es entsteht kein zweiter
    FQDN-Resolver und kein zweiter Konfigurationsparser. Bereits vorhandene Tenant-IDs bleiben unverändert, damit eine
    konfigurierte Identität nie überschrieben wird. Nur Member mit aufgelöster Konfiguration und nicht leerem FQDN werden
    aufgelöst; mehrdeutige Member behalten ihre leere ID und werden später mit ihrem Konfigurationsgrund ausgeschlossen.
    Die Funktion ruft Microsoft Graph nicht auf, authentifiziert keinen Member und aktiviert keine PIM-Rolle.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember oder Get-GovernanceConfiguredMemberMetadata.

    .OUTPUTS
    PSCustomObject je Member mit unveränderten Feldern und der kanonischen, kleingeschriebenen MemberTenantId.

    .NOTES
    Jeder FQDN wird durch den Sitzungs-Cache höchstens einmal über den öffentlichen OpenID-Metadatenendpunkt aufgelöst.
    Nicht auflösbare FQDNs bleiben mit leerer Tenant-ID erhalten und brechen nichts ab.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @()
    )

    $members = @($ConfiguredMember | Where-Object { $null -ne $_ })
    $resolved = [System.Collections.Generic.List[object]]::new()

    foreach ($member in $members) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        $memberTenantId = $memberTenantId.Trim()
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')).Trim()
        $configurationResolved = [bool] (
            Get-SafeProperty -InputObject $member -Name 'ConfigurationResolved' -Default $false
        )

        # Nur eindeutig konfigurierte Member mit fehlender ID werden aufgelöst; eine vorhandene ID bleibt maßgeblich.
        if (
            [string]::IsNullOrWhiteSpace($memberTenantId) -and
            $configurationResolved -and
            -not [string]::IsNullOrWhiteSpace($memberFqdn)
        ) {
            $resolvedTenantId = [string] (Resolve-GovernanceTenantId -Tenant $memberFqdn)

            if (-not [string]::IsNullOrWhiteSpace($resolvedTenantId)) {
                $memberTenantId = $resolvedTenantId
            }
        }

        $resolved.Add([pscustomobject]@{
                MemberName            = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
                MemberTenantFqdn      = $memberFqdn
                TenantPrimaryDomain   = [string] (Get-SafeProperty -InputObject $member -Name 'TenantPrimaryDomain')
                TenantId              = $memberTenantId
                MemberTenantId        = $memberTenantId
                Group                 = [string] (Get-SafeProperty -InputObject $member -Name 'Group')
                Prefix                = [string] (Get-SafeProperty -InputObject $member -Name 'Prefix')
                Groups                = [string[]] @(Get-SafeArray -InputObject $member -Name 'Groups')
                ConfigurationState    = [string] (Get-SafeProperty -InputObject $member -Name 'ConfigurationState')
                ConfigurationResolved = $configurationResolved
                ConfigurationError    = [string] (Get-SafeProperty -InputObject $member -Name 'ConfigurationError')
            })
    }

    return $resolved.ToArray()
}

function Get-GovernanceTemplateDeploymentOnboardingState {
    <#
    .SYNOPSIS
    Leitet den autoritativen Onboarding-Zustand je Member aus dem bereits gelesenen Master-Beziehungsbestand ab.

    .DESCRIPTION
    Diese rein lokale Funktion gehört ausschließlich zur sichtbaren Option [2]. Sie verwendet dieselbe Regel, die
    Get-GovernanceOnboardingMemberState für Option [1] anwendet: Mindestens eine aktive Governance-Beziehung, die über
    die kanonische governedTenantId zugeordnet ist, gilt als AlreadyOnboarded. Ohne aktive Beziehung ist der Member
    NotOnboarded. Fehlt der Beziehungsbestand insgesamt, ist der Zustand nicht verifizierbar und wird als
    OnboardingStateUnverified gemeldet; es wird nie behauptet, ein Member sei onboardet. Die Funktion ruft Microsoft
    Graph nicht auf, authentifiziert keinen Member und aktiviert keine PIM-Rolle.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember.

    .PARAMETER Relationship
    Bereits vollständig gelesener Master-Beziehungsbestand aller Status. Fehlt er, bleibt der Zustand unverifiziert.

    .OUTPUTS
    PSCustomObject je Member mit MemberTenantId, Status (AlreadyOnboarded, NotOnboarded oder OnboardingStateUnverified)
    und ActiveRelationshipCount.

    .NOTES
    Die Zuordnung erfolgt ausschließlich über die kanonische Tenant-ID; Anzeigename und FQDN entscheiden nie.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Relationship = $null
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $members = @($ConfiguredMember | Where-Object { $null -ne $_ })
    $inventoryAvailable = $null -ne $Relationship

    # Eine if-Anweisung entrollt ein einelementiges Array zum Skalar; deshalb wird die Sammlung ausdrücklich als Array geführt.
    $relationships = @()

    if ($inventoryAvailable) {
        $relationships = @($Relationship | Where-Object { $null -ne $_ })
    }

    # Aktive Beziehungen je governedTenantId einmal zählen; die Zuordnung folgt ausschließlich der kanonischen ID.
    $activeCountByTenantId = [System.Collections.Generic.Dictionary[string, int]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    # Der Schleifenname darf nicht wie der Parameter heißen: PowerShell vergleicht Variablennamen fallunabhängig, und
    # eine Zuweisung an den typisierten Parameter würde jedes Element wieder zu einem Array machen.
    foreach ($relationshipEntry in $relationships) {
        $status = [string] (Get-SafeProperty -InputObject $relationshipEntry -Name 'status')

        if (-not [string]::Equals($status, 'active', $comparison)) {
            continue
        }

        $governedTenantId = [string] (Get-SafeProperty -InputObject $relationshipEntry -Name 'governedTenantId')

        if ([string]::IsNullOrWhiteSpace($governedTenantId)) {
            continue
        }

        if ($activeCountByTenantId.ContainsKey($governedTenantId)) {
            $activeCountByTenantId[$governedTenantId]++
        }
        else {
            $activeCountByTenantId[$governedTenantId] = 1
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($member in $members) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        $activeCount = if (
            -not [string]::IsNullOrWhiteSpace($memberTenantId) -and
            $activeCountByTenantId.ContainsKey($memberTenantId)
        ) {
            [int] $activeCountByTenantId[$memberTenantId]
        }
        else {
            0
        }

        $status = if (-not $inventoryAvailable) {
            'OnboardingStateUnverified'
        }
        elseif ($activeCount -gt 0) {
            'AlreadyOnboarded'
        }
        else {
            'NotOnboarded'
        }

        $results.Add([pscustomobject]@{
                MemberTenantId          = $memberTenantId
                Status                  = $status
                ActiveRelationshipCount = $activeCount
            })
    }

    return $results.ToArray()
}

function Get-GovernanceTemplateDeploymentTargetMember {
    <#
    .SYNOPSIS
    Bewertet jeden konfigurierten Member als mögliches Bereitstellungsziel ohne Graph-Aufruf.

    .DESCRIPTION
    Diese rein lokale Bewertungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie verwendet ausschließlich
    die bereits geladene, strikte Member-Konfiguration und den bereits ermittelten Onboarding-Zustand. Sie ruft
    Microsoft Graph nicht auf, authentifiziert keinen Member und aktiviert keine PIM-Rolle. Jeder konfigurierte Member
    erhält genau ein Ergebnis: bereitstellungsfähig oder ausgeschlossen mit einem stabilen Grundcode und einem
    Klartextgrund. Ausgeschlossene Member werden nie stillschweigend entfernt.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember mit ConfigurationState, ConfigurationResolved,
    MemberTenantId, Group und ConfigurationError.

    .PARAMETER OnboardingCandidate
    Optionaler, bereits ermittelter Onboarding-Zustand im Schema von New-GovernanceOnboardingCandidate. Fehlt er, wird
    der Onboarding-Zustand ausdrücklich als nicht verifiziert behandelt und der Member ausgeschlossen.

    .OUTPUTS
    PSCustomObject je konfiguriertem Member mit MemberName, MemberTenantFqdn, TenantGroup, MemberTenantId, Eligible,
    ExclusionCode und ExclusionReason.

    .NOTES
    Die Reihenfolge der Prüfungen folgt der fachlichen Sicherheit: Konfiguration, Identität, Eindeutigkeit, Onboarding.
    Ein Member gilt nur dann als onboardet, wenn der autoritative Onboarding-Zustand AlreadyOnboarded meldet.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $OnboardingCandidate = @()
    )

    $members = @($ConfiguredMember | Where-Object { $null -ne $_ })
    $candidates = @($OnboardingCandidate | Where-Object { $null -ne $_ })

    # Der Onboarding-Zustand wird ausschließlich über die kanonische Tenant-ID zugeordnet; Anzeigenamen und FQDNs
    # entscheiden nie über die Eignung.
    $candidateByTenantId = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($candidate in $candidates) {
        $candidateTenantId = [string] (Get-SafeProperty -InputObject $candidate -Name 'MemberTenantId')

        if (
            -not [string]::IsNullOrWhiteSpace($candidateTenantId) -and
            -not $candidateByTenantId.ContainsKey($candidateTenantId)
        ) {
            $candidateByTenantId[$candidateTenantId] = $candidate
        }
    }

    # Eine Tenant-ID unter zwei FQDNs ist keine eindeutige Zielidentität.
    $tenantIdCounts = [System.Collections.Generic.Dictionary[string, int]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($member in $members) {
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            continue
        }

        if ($tenantIdCounts.ContainsKey($memberTenantId)) {
            $tenantIdCounts[$memberTenantId]++
        }
        else {
            $tenantIdCounts[$memberTenantId] = 1
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($member in $members) {
        $memberFqdn = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantFqdn')
        $memberName = [string] (Get-SafeProperty -InputObject $member -Name 'MemberName')
        $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'MemberTenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $member -Name 'TenantId')
        }

        $memberGroup = [string] (Get-SafeProperty -InputObject $member -Name 'Group')
        $configurationState = [string] (Get-SafeProperty -InputObject $member -Name 'ConfigurationState')
        $configurationResolved = [bool] (
            Get-SafeProperty -InputObject $member -Name 'ConfigurationResolved' -Default $false
        )
        $configurationError = ([string] (Get-SafeProperty -InputObject $member -Name 'ConfigurationError')).Trim()
        $exclusionCode = ''
        $exclusionReason = ''
        $onboardingStatus = ''

        if ($configurationState -eq 'AmbiguousMemberConfiguration') {
            $exclusionCode = 'MemberConfigurationAmbiguous'
            $exclusionReason = if ($configurationError) {
                $configurationError
            }
            else {
                'Die Member-Konfiguration ist mehrdeutig; es wird nie der erste Eintrag geraten.'
            }
        }
        elseif (-not $configurationResolved) {
            $exclusionCode = 'MemberIdentityUnresolved'
            $exclusionReason = if ($configurationError) {
                $configurationError
            }
            else {
                'Die Member-Identität ist nicht eindeutig aufgelöst.'
            }
        }
        elseif ([string]::IsNullOrWhiteSpace($memberTenantId) -or $memberTenantId -notmatch $script:GuidPattern) {
            $exclusionCode = 'MemberIdentityUnresolved'
            $exclusionReason = 'Die Member-Tenant-ID ist nicht verfügbar oder ungültig.'
        }
        elseif ($tenantIdCounts[$memberTenantId] -gt 1) {
            $exclusionCode = 'MemberIdentityUnresolved'
            $exclusionReason = 'Dieselbe Tenant-ID ist unter mehreren FQDNs konfiguriert; das Ziel ist nicht eindeutig.'
        }
        else {
            $candidate = if ($candidateByTenantId.ContainsKey($memberTenantId)) {
                $candidateByTenantId[$memberTenantId]
            }
            else {
                $null
            }

            if ($null -eq $candidate) {
                # Ohne autoritativen Onboarding-Zustand wird nie behauptet, der Member sei onboardet.
                $onboardingStatus = 'OnboardingStateUnverified'
                $exclusionCode = 'OnboardingStateUnverified'
                $exclusionReason = 'Onboarding-Status nicht verifizierbar.'
            }
            else {
                $onboardingStatus = [string] (Get-SafeProperty -InputObject $candidate -Name 'Status')

                if ($onboardingStatus -eq 'AlreadyOnboarded') {
                    $exclusionCode = ''
                    $exclusionReason = ''
                }
                elseif ($onboardingStatus -in @('ResolutionFailed', 'OnboardingStateUnverified')) {
                    # Ein nicht verifizierbarer Onboarding-Zustand ist kein fehlendes Onboarding; die Tenant-ID bleibt gültig.
                    $onboardingStatus = 'OnboardingStateUnverified'
                    $exclusionCode = 'OnboardingStateUnverified'
                    $exclusionReason = 'Onboarding-Status nicht verifizierbar.'
                }
                else {
                    $exclusionCode = 'MemberNotOnboarded'
                    $exclusionReason = switch ($onboardingStatus) {
                        'NotOnboarded' { 'Der Member ist noch nicht onboardet.' }
                        'PendingOnboarding' { 'Das Onboarding des Members ist noch nicht abgeschlossen.' }
                        default { "Der Onboarding-Zustand '$onboardingStatus' erlaubt keine Bereitstellung." }
                    }
                }
            }
        }

        # Die technische Spur nennt ausschließlich Identität und Zustand; sie erscheint nur mit -Diagnostic.
        Write-GovernanceTrace -Category PHASE -Message (
            "Member-Identität aufgelöst: $memberFqdn ($memberTenantId)"
        )
        Write-GovernanceTrace -Category PHASE -Message (
            "Onboarding-Status: $memberFqdn = $onboardingStatus"
        )

        $results.Add([pscustomobject]@{
                MemberName       = $memberName
                MemberTenantFqdn = $memberFqdn
                TenantGroup      = $memberGroup
                MemberTenantId   = $memberTenantId
                OnboardingState  = $onboardingStatus
                Eligible         = [string]::IsNullOrWhiteSpace($exclusionCode)
                ExclusionCode    = $exclusionCode
                ExclusionReason  = $exclusionReason
            })
    }

    return $results.ToArray()
}

function New-GovernanceTemplateDeploymentTarget {
    <#
    .SYNOPSIS
    Erzeugt den flüchtigen, strukturierten Zielauswahlvertrag für ein ausgewähltes Template.

    .DESCRIPTION
    Diese rein lokale Fabrikfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie verbindet das in Task 4
    ausgewählte Template mit dem ausdrücklich gewählten Bereitstellungsumfang und den bereits bewerteten Membern. Sie
    erzeugt ausschließlich ein Informationsobjekt: keinen Plan, keinen Request, keine Beziehung und keine Änderung an
    governanceRelationships.json. Die Ziel-Tenant-IDs sind eindeutig, duplikatfrei und in Konfigurationsreihenfolge.
    Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Template
    Der ausgewählte Auswahlkandidat aus Get-GovernanceTemplateDeploymentCandidate.

    .PARAMETER DeploymentScope
    SingleMember oder TenantGroup.

    .PARAMETER SelectedTenantGroup
    Der exakt konfigurierte Gruppenname bei DeploymentScope TenantGroup; sonst leer.

    .PARAMETER SelectedMemberTenantId
    Die exakte Tenant-ID des gewählten Members bei DeploymentScope SingleMember; sonst leer.

    .PARAMETER Member
    Bewertete Member aus Get-GovernanceTemplateDeploymentTargetMember.

    .OUTPUTS
    PSCustomObject mit TemplateId, TemplateVersion, TemplateManagementState, DeploymentScope, SelectedTenantGroup,
    TargetMemberTenantIds, EligibleMembers, ExcludedMembers und ExclusionReasons.

    .NOTES
    Der Vertrag ist bewusst flüchtig und wird nicht persistiert. Er verändert keinen bestehenden Ergebnisvertrag.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template,

        [Parameter(Mandatory)]
        [ValidateSet('SingleMember', 'TenantGroup')]
        [string] $DeploymentScope,

        [AllowEmptyString()]
        [string] $SelectedTenantGroup = '',

        [AllowEmptyString()]
        [string] $SelectedMemberTenantId = '',

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Member = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $evaluated = @($Member | Where-Object { $null -ne $_ })
    $scoped = if ($DeploymentScope -eq 'TenantGroup') {
        @(
            $evaluated | Where-Object {
                [string]::Equals([string] $_.TenantGroup, $SelectedTenantGroup, $comparison)
            }
        )
    }
    else {
        @(
            $evaluated | Where-Object {
                [string]::Equals([string] $_.MemberTenantId, $SelectedMemberTenantId, $comparison)
            }
        )
    }
    $eligible = [System.Collections.Generic.List[object]]::new()
    $excluded = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $scoped) {
        if ([bool] $entry.Eligible) {
            $eligible.Add($entry)
        }
        else {
            $excluded.Add($entry)
        }
    }

    # Ziel-IDs: exakt, duplikatfrei und in Konfigurationsreihenfolge.
    $targetIds = [System.Collections.Generic.List[string]]::new()
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($entry in $eligible) {
        $tenantId = [string] $entry.MemberTenantId

        if (-not [string]::IsNullOrWhiteSpace($tenantId) -and $seenIds.Add($tenantId)) {
            $targetIds.Add($tenantId)
        }
    }

    $exclusionReasons = [System.Collections.Generic.List[string]]::new()

    foreach ($entry in $excluded) {
        $code = [string] $entry.ExclusionCode

        if (-not [string]::IsNullOrWhiteSpace($code) -and -not $exclusionReasons.Contains($code)) {
            $exclusionReasons.Add($code)
        }
    }

    return [pscustomobject]@{
        TemplateId              = [string] $Template.TemplateId
        TemplateVersion         = $Template.Version
        TemplateManagementState = [string] $Template.TemplateManagementState
        DeploymentScope         = $DeploymentScope
        SelectedTenantGroup     = if ($DeploymentScope -eq 'TenantGroup') { $SelectedTenantGroup } else { '' }
        TargetMemberTenantIds   = [string[]] $targetIds.ToArray()
        EligibleMembers         = [object[]] $eligible.ToArray()
        ExcludedMembers         = [object[]] $excluded.ToArray()
        ExclusionReasons        = [string[]] $exclusionReasons.ToArray()
    }
}

function Write-GovernanceTemplateDeploymentScopeMenu {
    <#
    .SYNOPSIS
    Zeigt den Bereitstellungsumfang für das ausgewählte Template.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich bereits
    ermittelte Felder des ausgewählten Templates und bietet genau vier Umfänge an: einen bestimmten Member sowie die
    drei konfigurierten Tenant-Gruppen Bank, Inhouse und Resource. Es wird kein Umfang automatisch gewählt. Die
    Gruppenbezeichnungen stammen ausschließlich aus dem vorhandenen Konfigurationsmodell; es wird keine
    Gruppenzugehörigkeit fest verdrahtet. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER Template
    Der ausgewählte Auswahlkandidat aus Get-GovernanceTemplateDeploymentCandidate.

    .PARAMETER TenantGroup
    Gruppen aus Get-TenantGroupList. Fehlt eine Gruppe in der Konfiguration, bleibt ihre Zeile sichtbar und wird als
    nicht verfügbar gekennzeichnet; es wird keine Gruppenzugehörigkeit erfunden.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Funktion wählt keinen Umfang automatisch; der Operator muss ihn ausdrücklich auswählen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $TenantGroup = @()
    )

    $title = 'BEREITSTELLUNGSUMFANG'
    $versionText = if ($null -eq $Template.Version) { 'Version unbekannt' } else { "v$($Template.Version)" }
    $groups = @($TenantGroup | Where-Object { $null -ne $_ })

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text "Template: $($Template.DisplayName) | $versionText" -Wrap
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text '[1] Einen bestimmten Member eingeben'

    # Die drei Gruppenzeilen folgen der festen Reihenfolge des Konfigurationsmodells; eine fehlende Gruppe wird
    # ausdrücklich als nicht verfügbar gekennzeichnet und nie durch eine erfundene Zugehörigkeit ersetzt.
    $groupIndex = 2

    foreach ($groupName in @($script:TenantGroupPrefixes.Keys)) {
        $configuredGroup = @(
            $groups | Where-Object {
                [string]::Equals([string] $_.Name, [string] $groupName, [System.StringComparison]::OrdinalIgnoreCase)
            }
        )
        $groupLabel = Get-GovernanceTenantGroupDisplayName -GroupName ([string] $groupName)
        $suffix = if ($configuredGroup.Count -gt 0) { '' } else { ' | nicht verfügbar' }

        Write-GovernanceMenuLine -Text "[$groupIndex] $groupLabel Tenant-Gruppe$suffix" -Wrap
        $groupIndex++
    }

    Write-GovernanceMenuLine -Text '[H] Zurück zur Template-Auswahl'
}

function Read-GovernanceTemplateDeploymentScope {
    <#
    .SYNOPSIS
    Liest den ausdrücklich gewählten Bereitstellungsumfang.

    .DESCRIPTION
    Diese reine Konsolenfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie akzeptiert genau 1, 2, 3, 4 oder H.
    Die Nummern 2, 3 und 4 entsprechen den konfigurierten Tenant-Gruppen Bank, Inhouse und Resource. Eine leere oder
    ungültige Eingabe wird mit einer knappen Warnung wiederholt; es wird nie ein Umfang automatisch gewählt. Microsoft
    Graph wird nicht aufgerufen.

    .PARAMETER HostUi
    Optionale Host-UI für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. SingleMember, tenantGroupBank, tenantGroupInhouse, tenantGroupResource oder Back.

    .NOTES
    Es wird nie ein Umfang automatisch gewählt; eine leere oder ungültige Eingabe wird wiederholt.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    # Die Zuordnung folgt ausschließlich dem vorhandenen Konfigurationsmodell; es wird keine Gruppe fest verdrahtet.
    $groupNames = @($script:TenantGroupPrefixes.Keys)

    while ($true) {
        Write-Log -Symbol Wait -Message 'Ziel auswählen:'
        $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

        # Eine leere Eingabe wählt bewusst keinen Umfang; es wird nie automatisch ein Umfang bestimmt.
        if ([string]::IsNullOrWhiteSpace($answer)) {
            return 'Back'
        }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return 'Back'
        }

        if ($answer -eq '1') {
            return 'SingleMember'
        }

        $number = 0

        if ([int]::TryParse($answer, [ref] $number) -and $number -ge 2 -and $number -le ($groupNames.Count + 1)) {
            return [string] $groupNames[$number - 2]
        }

        Write-Log -Level WARN -Message (
            'Bitte [1] für einen Member, [2] für Bank, [3] für Inhouse, [4] für Resource oder [H] eingeben.'
        )
    }
}

function Write-GovernanceTemplateDeploymentMemberInput {
    <#
    .SYNOPSIS
    Zeigt die Eingabeaufforderung für einen Member-FQDN.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich die
    Überschrift und den Hinweis, dass ein konfigurierter Member-FQDN erwartet wird. Ein Anzeigename und eine freie
    Tenant-ID sind ausdrücklich kein Ersatz für den FQDN. Microsoft Graph wird nicht aufgerufen.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Der eingegebene FQDN ist ausschließlich ein Suchwert; die Zielidentität ist immer die aufgelöste kanonische
    Member-Tenant-ID.
    #>
    param()

    $title = 'ZIEL-MEMBER'

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text 'Konfigurierten Member-FQDN eingeben; [H] kehrt zum Bereitstellungsumfang zurück.' -Wrap
}

function Resolve-GovernanceTemplateDeploymentMemberFqdn {
    <#
    .SYNOPSIS
    Löst einen eingegebenen Member-FQDN ausschließlich gegen die konfigurierten Member auf.

    .DESCRIPTION
    Diese rein lokale Funktion gehört ausschließlich zur sichtbaren Option [2]. Sie trimmt die Eingabe, weist leere und
    syntaktisch ungültige FQDNs zurück und vergleicht den Wert ohne Beachtung der Groß-/Kleinschreibung ausschließlich
    mit den konfigurierten Member-FQDNs. Ein Anzeigename und eine freie Tenant-ID werden nie als Ersatz akzeptiert. Bei
    mehreren Treffern gilt der FQDN als mehrdeutig und wird nie auf den ersten Eintrag abgebildet. Die Funktion ruft
    Microsoft Graph nicht auf, authentifiziert keinen Member und aktiviert keine PIM-Rolle.

    .PARAMETER Fqdn
    Die eingegebene Zeichenfolge.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember.

    .OUTPUTS
    PSCustomObject mit Decision (Selected, Invalid, Unknown, Ambiguous, Back) und Member. Bei Decision Selected enthält
    Member genau einen konfigurierten Member.

    .NOTES
    Die Zuordnung erfolgt ausschließlich über den konfigurierten FQDN; die Zielidentität bleibt die kanonische
    Member-Tenant-ID.
    #>
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Fqdn = '',

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @()
    )

    $trimmed = ([string] $Fqdn).Trim()

    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return [pscustomobject]@{ Decision = 'Back'; Member = $null }
    }

    if ($trimmed.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Decision = 'Back'; Member = $null }
    }

    # Eine freie Tenant-ID ist kein Ersatz für den konfigurierten FQDN und wird ausdrücklich zurückgewiesen.
    if ($trimmed -match $script:GuidPattern) {
        return [pscustomobject]@{ Decision = 'Invalid'; Member = $null }
    }

    if (-not (Test-TenantIdentifier -Value $trimmed)) {
        return [pscustomobject]@{ Decision = 'Invalid'; Member = $null }
    }

    $fqdnMatches = @(
        $ConfiguredMember | Where-Object {
            $null -ne $_ -and [string]::Equals(
                ([string] (Get-SafeProperty -InputObject $_ -Name 'MemberTenantFqdn')).Trim(),
                $trimmed,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        }
    )

    if ($fqdnMatches.Count -eq 0) {
        return [pscustomobject]@{ Decision = 'Unknown'; Member = $null }
    }

    if ($fqdnMatches.Count -gt 1) {
        return [pscustomobject]@{ Decision = 'Ambiguous'; Member = $null }
    }

    return [pscustomobject]@{ Decision = 'Selected'; Member = $fqdnMatches[0] }
}

function Read-GovernanceTemplateDeploymentMemberFqdn {
    <#
    .SYNOPSIS
    Liest einen Member-FQDN und löst ihn gegen die konfigurierten Member auf.

    .DESCRIPTION
    Diese reine Konsolenfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt die Eingabeaufforderung, liest
    den FQDN und übergibt ihn an Resolve-GovernanceTemplateDeploymentMemberFqdn. Eine ungültige, unbekannte oder
    mehrdeutige Eingabe wird mit einem knappen Grund wiederholt; H und eine leere Eingabe beenden die Eingabe ohne
    Ergebnis. Microsoft Graph wird nicht aufgerufen.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember.

    .PARAMETER HostUi
    Optionale Host-UI für deterministische Offline-Pester-Tests.

    .OUTPUTS
    PSCustomObject mit Decision (Selected, Back) und Member. Bei Decision Back ist Member $null.

    .NOTES
    Der eingegebene FQDN ist ausschließlich ein Suchwert; die Zielidentität ist immer die aufgelöste kanonische
    Member-Tenant-ID.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    while ($true) {
        Write-GovernanceTemplateDeploymentMemberInput
        Write-Log -Symbol Wait -Message 'Member-FQDN eingeben:'
        $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }
        $resolutionParameters = @{
            Fqdn             = $answer
            ConfiguredMember = @($ConfiguredMember)
        }
        $resolution = Resolve-GovernanceTemplateDeploymentMemberFqdn @resolutionParameters

        switch ($resolution.Decision) {
            'Selected' {
                return [pscustomobject]@{ Decision = 'Selected'; Member = $resolution.Member }
            }
            'Back' {
                return [pscustomobject]@{ Decision = 'Back'; Member = $null }
            }
            'Invalid' {
                Write-Log -Level WARN -Message (
                    'Der eingegebene Wert ist kein gültiger Member-FQDN; ein Anzeigename oder eine freie Tenant-ID ' +
                    'wird nicht akzeptiert.'
                )
            }
            'Unknown' {
                Write-Log -Level WARN -Message 'Der FQDN gehört zu keinem konfigurierten Member.'
            }
            'Ambiguous' {
                Write-Log -Level WARN -Message (
                    'Der FQDN ist mehreren konfigurierten Membern zugeordnet; es wird kein Eintrag geraten.'
                )
            }
            default {
                Write-Log -Level WARN -Message 'Der FQDN konnte nicht aufgelöst werden.'
            }
        }
    }
}

function Write-GovernanceDeploymentProgress {
    <#
    .SYNOPSIS
    Zeigt den tatsächlichen Ausführungsfortschritt eines Members während der Bereitstellung.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren
    Option [2]. Sie zeigt ausschließlich bereits gesetzte strukturierte Felder eines ausgeführten Memberplans: die
    Member-Identität, die tatsächliche Request-Erstellung oder -Wiederverwendung, das Annahmeergebnis und das
    Verifikationsergebnis. Es wird kein Fortschritt simuliert und keine Aktion behauptet, die nicht stattgefunden hat.
    Die Funktion ruft Microsoft Graph nicht auf und verändert kein Ergebnisobjekt.

    .PARAMETER MemberPlan
    Ausgeführter Memberplan aus Invoke-GovernanceMaintenanceUpdateExecution.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Meldungen ergänzen die bestehenden Lebenszyklusmeldungen und wiederholen sie nicht.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberPlan
    )

    $memberName = [string] (Get-SafeProperty -InputObject $MemberPlan -Name 'MemberName')
    $memberFqdn = [string] (Get-SafeProperty -InputObject $MemberPlan -Name 'MemberTenantFqdn')
    $label = if (-not [string]::IsNullOrWhiteSpace($memberName) -and -not [string]::IsNullOrWhiteSpace($memberFqdn)) {
        "$memberName | $memberFqdn"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($memberName)) {
        $memberName
    }
    else {
        $memberFqdn
    }

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $label -Wrap

    foreach ($item in @(Get-SafeArray -InputObject $MemberPlan -Name 'Items')) {
        $creationStatus = [string] (Get-SafeProperty -InputObject $item -Name 'CreationStatus')
        $requestId = [string] (Get-SafeProperty -InputObject $item -Name 'RequestId')
        $acceptanceStatus = [string] (Get-SafeProperty -InputObject $item -Name 'AcceptanceStatus')
        $verificationStatus = [string] (Get-SafeProperty -InputObject $item -Name 'VerificationStatus')
        $state = [string] (Get-SafeProperty -InputObject $item -Name 'State')
        $reason = [string] (Get-SafeProperty -InputObject $item -Name 'Reason')

        # Request-Erstellung und Wiederverwendung werden nie verwechselt.
        if ($creationStatus -eq 'Created' -and -not [string]::IsNullOrWhiteSpace($requestId)) {
            Write-GovernanceMenuLine -Text 'Governance Request erstellen...'
            Write-GovernanceMenuLine -Text "Request erstellt: $requestId" -Wrap
        }
        elseif ($creationStatus -eq 'Failed') {
            Write-GovernanceMenuLine -Text 'Request-Erstellung fehlgeschlagen.'
            Write-GovernanceMenuLine -Text "Grund: $reason" -Wrap
        }
        elseif (
            $state -in @('Missing_PendingRequest', 'Stale_PendingRequest') -and
            -not [string]::IsNullOrWhiteSpace($requestId)
        ) {
            Write-GovernanceMenuLine -Text "Vorhandener Request wird verwendet: $requestId" -Wrap
        }

        if ($acceptanceStatus -eq 'Accepted') {
            Write-GovernanceMenuLine -Text 'Member-Anmeldung erforderlich.'
            Write-GovernanceMenuLine -Text 'Request zur Annahme vorgelegt.'
            Write-GovernanceMenuLine -Text 'Request angenommen.'
        }
        elseif ($acceptanceStatus -eq 'Failed') {
            Write-GovernanceMenuLine -Text 'Request-Annahme fehlgeschlagen.'
            Write-GovernanceMenuLine -Text "Grund: $reason" -Wrap
        }
        elseif ($acceptanceStatus -eq 'Pending' -and -not [string]::IsNullOrWhiteSpace($requestId)) {
            Write-GovernanceMenuLine -Text 'Genehmigung ausstehend.'
            Write-GovernanceMenuLine -Text "Request-ID: $requestId" -Wrap
        }

        if ($verificationStatus -eq 'Verified') {
            Write-GovernanceMenuLine -Text 'Governance-Beziehung wird verifiziert...'

            if ([string] (Get-SafeProperty -InputObject $item -Name 'TransitionType') -eq 'CreatedNewRelationship') {
                Write-GovernanceMenuLine -Text 'Neue Beziehung erfolgreich verifiziert.'
            }
            else {
                Write-GovernanceMenuLine -Text 'Beziehung erfolgreich aktualisiert und verifiziert.'
            }
        }
        elseif ($verificationStatus -eq 'Unverified') {
            Write-GovernanceMenuLine -Text 'Beziehung noch nicht verifiziert.'
            Write-GovernanceMenuLine -Text 'Request angenommen, endgültiger Beziehungszustand unbestätigt.' -Wrap
        }
        elseif ($verificationStatus -eq 'Failed') {
            Write-GovernanceMenuLine -Text 'Verifikation fehlgeschlagen.'
            Write-GovernanceMenuLine -Text "Grund: $reason" -Wrap
        }
    }
}

function Write-GovernanceDeploymentResult {
    <#
    .SYNOPSIS
    Zeigt das abgeschlossene Bereitstellungsergebnis kompakt mit den vier Kernzählern und den offenen Befunden.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren
    Option [2]. Sie zeigt ausschließlich bereits ermittelte Felder des strukturierten Ergebnisses: die vier Kernzähler
    Member geprüft, Neue Beziehungen, Aktualisiert und Fehlgeschlagen sowie ausschließlich dann weitere Angaben, wenn
    sie tatsächlich auftreten: ausstehende Genehmigungen, blockierte Elemente, ausgeschlossene Member und nicht
    verifizierte Änderungen. Nullzähler werden ausgeblendet. Die vollständige Evidenz bleibt der Ansicht
    [D] Ausgabedetails vorbehalten. Die Funktion erzeugt keinen Request, keine Beziehung und ruft Microsoft Graph nicht
    auf.

    .PARAMETER Result
    Strukturiertes Ergebnis aus Invoke-GovernanceTemplateDeployment.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Es werden keine Tokens, keine Autorisierungsheader und keine Rohobjekte ausgegeben. Nur verifizierte Beziehungen
    zählen als erstellt oder aktualisiert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $title = 'AUSGABE ABGESCHLOSSEN'
    $perMember = @(Get-SafeArray -InputObject $Result -Name 'PerMemberResults')
    $verifiedNew = [int] (Get-SafeProperty -InputObject $Result -Name 'RelationshipsCreatedVerified' -Default 0)
    $verifiedUpdated = [int] (Get-SafeProperty -InputObject $Result -Name 'RelationshipsUpdatedVerified' -Default 0)
    $failed = [int] (Get-SafeProperty -InputObject $Result -Name 'FailedCount' -Default 0)
    $pending = [int] (Get-SafeProperty -InputObject $Result -Name 'PendingCount' -Default 0)
    $blocked = [int] (Get-SafeProperty -InputObject $Result -Name 'BlockedCount' -Default 0)
    $excluded = [int] (Get-SafeProperty -InputObject $Result -Name 'ExcludedCount' -Default 0)
    $unverified = [int] (Get-SafeProperty -InputObject $Result -Name 'UnverifiedCount' -Default 0)

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'

    # Die vier Kernzähler bleiben unabhängig von ihrem Wert sichtbar; sie bilden das Standardlayout.
    $counters = [System.Collections.Generic.List[string]]::new()
    $counters.Add("Member geprüft: $($perMember.Count)")
    $counters.Add("Neue Beziehungen: $verifiedNew")
    $counters.Add("Aktualisiert: $verifiedUpdated")
    $counters.Add("Fehlgeschlagen: $failed")

    # Weitere Angaben erscheinen ausschließlich, wenn sie tatsächlich auftreten.
    foreach ($counterEntry in @(
            @{ Label = 'Genehmigung ausstehend'; Value = $pending }
            @{ Label = 'Blockiert'; Value = $blocked }
            @{ Label = 'Ausgeschlossen'; Value = $excluded }
            @{ Label = 'Nicht verifiziert'; Value = $unverified }
        )) {
        if ([int] $counterEntry.Value -gt 0) {
            $counters.Add("$($counterEntry.Label): $($counterEntry.Value)")
        }
    }

    Write-GovernanceCounterLine -Item $counters.ToArray()

    # Ohne jede Änderung erscheint ein knapper Hinweis statt einer reinen Nullzeile.
    if ($verifiedNew -eq 0 -and $verifiedUpdated -eq 0 -and $failed -eq 0 -and $pending -eq 0 -and $blocked -eq 0 -and $unverified -eq 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'Keine Änderungen erforderlich.' -Wrap
    }
}

function Write-GovernanceDeploymentDetails {
    <#
    .SYNOPSIS
    Zeigt die vollständige operative Evidenz eines abgeschlossenen Bereitstellungslaufs, gruppiert nach Member.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur kontrollierten Template-Bereitstellung der sichtbaren
    Option [2]. Sie liest ausschließlich das bereits ermittelte strukturierte Ergebnis und zeigt die vollständige
    Evidenz: Template-Identität, Umfang, Ziel-Tenant-IDs, je Member die geplante Aktion, den Ausgangszustand, die
    Request-Erstellung oder -Wiederverwendung, Request-IDs, das Annahmeergebnis, Beziehungs-IDs, Versionsübergänge,
    den Übergangstyp, den Verifikationsstatus sowie ausstehende, blockierte, ausgeschlossene und fehlgeschlagene
    Elemente. Leere Abschnitte werden vollständig ausgelassen. Die Funktion ruft Microsoft Graph nicht auf, wiederholt
    keine Ausführung und verändert kein Ergebnisobjekt.

    .PARAMETER Result
    Strukturiertes Ergebnis aus Invoke-GovernanceTemplateDeployment.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Es werden keine Tokens, keine Autorisierungsheader und keine Rohobjekte ausgegeben. OriginalObject wird nie
    ausgegeben.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $versionText = if ($null -eq (Get-SafeProperty -InputObject $Result -Name 'TemplateVersion')) {
        'Version unbekannt'
    }
    else {
        "v$((Get-SafeProperty -InputObject $Result -Name 'TemplateVersion'))"
    }
    $perMember = @(Get-SafeArray -InputObject $Result -Name 'PerMemberResults')
    $memberPlans = @(Get-SafeArray -InputObject $Result -Name 'MemberPlan')

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text 'BEREITSTELLUNG' -Color 'Cyan'
    Write-GovernanceMenuLine -Text '--------------' -Color 'DarkGray'
    Write-GovernanceMenuLine -Text (
        "Template: $([string] (Get-SafeProperty -InputObject $Result -Name 'TemplateDisplayName')) | $versionText"
    ) -Wrap
    Write-GovernanceMenuLine -Text (
        "Template-ID: $([string] (Get-SafeProperty -InputObject $Result -Name 'TemplateId'))"
    ) -Wrap

    if ([string] (Get-SafeProperty -InputObject $Result -Name 'DeploymentScope') -eq 'TenantGroup') {
        $groupName = [string] (Get-SafeProperty -InputObject $Result -Name 'SelectedTenantGroup')
        Write-GovernanceMenuLine -Text (
            "Zielgruppe: $(Get-GovernanceTenantGroupDisplayName -GroupName $groupName) | $groupName"
        ) -Wrap
    }
    else {
        Write-GovernanceMenuLine -Text 'Zielgruppe: Einzelner Member'
    }

    $targetIds = @(Get-SafeArray -InputObject $Result -Name 'TargetMemberTenantIds')

    if ($targetIds.Count -gt 0) {
        Write-GovernanceMenuLine -Text "Ziel-Tenant-IDs: $($targetIds -join ', ')" -Wrap
    }

    # Je Member werden ausschließlich die tatsächlich gesetzten Zustände und Evidenzen gezeigt.
    foreach ($memberResult in $perMember) {
        $memberName = [string] (Get-SafeProperty -InputObject $memberResult -Name 'MemberName')
        $memberFqdn = [string] (Get-SafeProperty -InputObject $memberResult -Name 'MemberTenantFqdn')
        $memberTenantId = [string] (Get-SafeProperty -InputObject $memberResult -Name 'MemberTenantId')
        $label = if (-not [string]::IsNullOrWhiteSpace($memberName) -and -not [string]::IsNullOrWhiteSpace($memberFqdn)) {
            "$memberName | $memberFqdn"
        }
        elseif (-not [string]::IsNullOrWhiteSpace($memberName)) {
            $memberName
        }
        elseif (-not [string]::IsNullOrWhiteSpace($memberFqdn)) {
            $memberFqdn
        }
        else {
            "Tenant-ID: $memberTenantId"
        }

        Write-Log -Message ''
        Write-GovernanceMenuLine -Text $label -Wrap

        if (-not [string]::IsNullOrWhiteSpace($memberTenantId)) {
            Write-GovernanceMenuLine -Text "  Tenant-ID: $memberTenantId" -Wrap
        }

        $state = [string] (Get-SafeProperty -InputObject $memberResult -Name 'State')
        $action = [string] (Get-SafeProperty -InputObject $memberResult -Name 'Action')
        $stateText = switch ($state) {
            'Current' { 'Bereits aktuell' }
            'Accepted_Verified' { 'Verifiziert' }
            'Accepted_Unverified' { 'Angenommen, nicht verifiziert' }
            'Missing_NoRequest' { 'Neue Beziehung geplant' }
            'Stale_NoRequest' { 'Aktualisierung geplant' }
            'Missing_PendingRequest' { 'Offener Request angenommen' }
            'Stale_PendingRequest' { 'Offener Request angenommen' }
            'RequestCreated' { 'Request angelegt' }
            'AcceptanceSkipped' { 'Annahme übersprungen' }
            'Excluded' { 'Ausgeschlossen' }
            'RequestCreationFailed' { 'Request-Erstellung fehlgeschlagen' }
            'AcceptanceFailed' { 'Request-Annahme fehlgeschlagen' }
            'VerificationFailed' { 'Verifikation fehlgeschlagen' }
            default { 'Blockiert' }
        }

        Write-GovernanceMenuLine -Text "  Zustand: $stateText" -Wrap

        if (-not [string]::IsNullOrWhiteSpace($action)) {
            Write-GovernanceMenuLine -Text "  Aktion: $action" -Wrap
        }

        $requestId = [string] (Get-SafeProperty -InputObject $memberResult -Name 'RequestId')

        if (-not [string]::IsNullOrWhiteSpace($requestId)) {
            Write-GovernanceMenuLine -Text "  Request-ID: $requestId" -Wrap
        }

        foreach ($relationshipId in @(Get-SafeArray -InputObject $memberResult -Name 'RelationshipIds')) {
            Write-GovernanceMenuLine -Text "  Beziehung-ID: $relationshipId" -Wrap
        }

        $transitionType = [string] (Get-SafeProperty -InputObject $memberResult -Name 'TransitionType')

        if (-not [string]::IsNullOrWhiteSpace($transitionType)) {
            Write-GovernanceMenuLine -Text "  Übergang: $transitionType" -Wrap
        }

        $verificationStatus = [string] (Get-SafeProperty -InputObject $memberResult -Name 'VerificationStatus')

        if (-not [string]::IsNullOrWhiteSpace($verificationStatus)) {
            Write-GovernanceMenuLine -Text "  Verifikation: $verificationStatus" -Wrap
        }

        $reason = [string] (Get-SafeProperty -InputObject $memberResult -Name 'Reason')

        if (-not [string]::IsNullOrWhiteSpace($reason)) {
            Write-GovernanceMenuLine -Text "  $reason" -Wrap
        }
    }

    # Die Item-Evidenz stammt aus den ausgeführten Memberplänen; sie ergänzt Baseline- und Endbeziehung.
    $items = @(
        $memberPlans | ForEach-Object { @(Get-SafeArray -InputObject $_ -Name 'Items') }
    )

    if ($items.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'ITEM-EVIDENZ'
        Write-GovernanceMenuLine -Text '------------'

        foreach ($item in $items) {
            $itemTemplateId = [string] (Get-SafeProperty -InputObject $item -Name 'TemplateId')
            $desiredVersion = Get-SafeProperty -InputObject $item -Name 'DesiredVersion'
            $initialState = [string] (Get-SafeProperty -InputObject $item -Name 'InitialRelationshipState')
            $initialIds = @(Get-SafeArray -InputObject $item -Name 'InitialRelationshipIds')
            $initialVersions = @(Get-SafeArray -InputObject $item -Name 'InitialRelationshipVersions')
            $finalIds = @(Get-SafeArray -InputObject $item -Name 'FinalRelationshipIds')
            $finalVersions = @(Get-SafeArray -InputObject $item -Name 'FinalRelationshipVersions')
            $creationStatus = [string] (Get-SafeProperty -InputObject $item -Name 'CreationStatus')
            $acceptanceStatus = [string] (Get-SafeProperty -InputObject $item -Name 'AcceptanceStatus')
            $itemVerification = [string] (Get-SafeProperty -InputObject $item -Name 'VerificationStatus')

            Write-GovernanceMenuLine -Text (
                "Template-ID: $itemTemplateId | Zielversion: $desiredVersion | Ausgangslage: $initialState"
            ) -Wrap

            if ($initialIds.Count -gt 0) {
                Write-GovernanceMenuLine -Text (
                    "  Ausgangs-Beziehung: $($initialIds -join ', ') | Version: $($initialVersions -join ', ')"
                ) -Wrap
            }

            if ($finalIds.Count -gt 0) {
                Write-GovernanceMenuLine -Text (
                    "  End-Beziehung: $($finalIds -join ', ') | Version: $($finalVersions -join ', ')"
                ) -Wrap
            }

            foreach ($evidenceEntry in @(
                    @{ Label = 'Request-Erstellung'; Value = $creationStatus }
                    @{ Label = 'Request-Annahme'; Value = $acceptanceStatus }
                    @{ Label = 'Verifikation'; Value = $itemVerification }
                )) {
                if (-not [string]::IsNullOrWhiteSpace([string] $evidenceEntry.Value) -and [string] $evidenceEntry.Value -ne 'NotAttempted') {
                    Write-GovernanceMenuLine -Text "  $($evidenceEntry.Label): $($evidenceEntry.Value)" -Wrap
                }
            }
        }
    }

    # Ausstehende, blockierte, ausgeschlossene und fehlgeschlagene Elemente bleiben mit Grund sichtbar.
    $openItems = @(
        $items | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'State') -in @(
                'Missing_PendingRequest', 'Stale_PendingRequest', 'RequestCreated',
                'AcceptanceSkipped', 'Accepted_Unverified'
            )
        }
    )

    if ($openItems.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'AUSSTEHENDE REQUESTS'
        Write-GovernanceMenuLine -Text '--------------------'

        foreach ($item in $openItems) {
            Write-GovernanceMenuLine -Text (
                "Request-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'RequestId')) | " +
                "Template-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'TemplateId'))"
            ) -Wrap
            Write-GovernanceMenuLine -Text "  $([string] (Get-SafeProperty -InputObject $item -Name 'Reason'))" -Wrap
        }
    }

    $blockedItems = @(
        $items | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'State') -in @(
                'Blocked', 'DataUnavailable', 'ConflictingPendingRequest',
                'DuplicatePendingRequests', 'DuplicateActiveRelationships'
            )
        }
    )

    if ($blockedItems.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'BLOCKIERTE ELEMENTE'
        Write-GovernanceMenuLine -Text '-------------------'

        foreach ($item in $blockedItems) {
            Write-GovernanceMenuLine -Text (
                "Template-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'TemplateId')) | " +
                "Zustand: $([string] (Get-SafeProperty -InputObject $item -Name 'State'))"
            ) -Wrap
            Write-GovernanceMenuLine -Text "  $([string] (Get-SafeProperty -InputObject $item -Name 'Reason'))" -Wrap
        }
    }

    $failedItems = @(
        $items | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'State') -in @(
                'RequestCreationFailed', 'AcceptanceFailed', 'VerificationFailed'
            )
        }
    )

    if ($failedItems.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'FEHLGESCHLAGENE ELEMENTE'
        Write-GovernanceMenuLine -Text '------------------------'

        foreach ($item in $failedItems) {
            Write-GovernanceMenuLine -Text (
                "Template-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'TemplateId')) | " +
                "Zustand: $([string] (Get-SafeProperty -InputObject $item -Name 'State'))"
            ) -Wrap
            Write-GovernanceMenuLine -Text "  $([string] (Get-SafeProperty -InputObject $item -Name 'Reason'))" -Wrap

            foreach ($diagnosticText in @(Get-SafeArray -InputObject $item -Name 'Diagnostics')) {
                Write-GovernanceMenuLine -Text "  $([string] $diagnosticText)" -Wrap
            }
        }
    }

    $excludedMembers = @($perMember | Where-Object { [string] $_.State -eq 'Excluded' })

    if ($excludedMembers.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'AUSGESCHLOSSENE MEMBER'
        Write-GovernanceMenuLine -Text '----------------------'

        foreach ($memberResult in $excludedMembers) {
            $memberName = [string] (Get-SafeProperty -InputObject $memberResult -Name 'MemberName')
            $memberFqdn = [string] (Get-SafeProperty -InputObject $memberResult -Name 'MemberTenantFqdn')
            $label = if ([string]::IsNullOrWhiteSpace($memberName)) { $memberFqdn } else { "$memberName | $memberFqdn" }

            Write-GovernanceMenuLine -Text "$label | $([string] (Get-SafeProperty -InputObject $memberResult -Name 'Reason'))" -Wrap
        }
    }

    $unverifiedItems = @(
        $items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'State') -eq 'Accepted_Unverified' }
    )

    if ($unverifiedItems.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'NICHT VERIFIZIERTE ÄNDERUNGEN'
        Write-GovernanceMenuLine -Text '-----------------------------'

        foreach ($item in $unverifiedItems) {
            Write-GovernanceMenuLine -Text (
                "Request-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'RequestId')) | " +
                "Template-ID: $([string] (Get-SafeProperty -InputObject $item -Name 'TemplateId'))"
            ) -Wrap
            Write-GovernanceMenuLine -Text "  $([string] (Get-SafeProperty -InputObject $item -Name 'Reason'))" -Wrap
        }
    }

    $diagnostics = @(Get-SafeArray -InputObject $Result -Name 'Diagnostics')

    if ($diagnostics.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'DIAGNOSE'
        Write-GovernanceMenuLine -Text '--------'

        foreach ($diagnosticText in $diagnostics) {
            Write-GovernanceMenuLine -Text ([string] $diagnosticText) -Wrap
        }
    }
}

function Write-GovernanceTemplateDeploymentTargetResult {
    <#
    .SYNOPSIS
    Zeigt das abgeschlossene, rein lesende Zielauswahlergebnis.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich bereits
    ermittelte Felder des Zielauswahlvertrags: Template-Identität, Umfang, Zielgruppe oder Ziel-Member, Zähler und die
    ausgeschlossenen Member mit ihrem tatsächlichen Grund. Sie erzeugt keinen Plan, keinen Request und keine Beziehung
    und ruft Microsoft Graph nicht auf. Ausgeschlossene Member erscheinen mit ihrem tatsächlichen Grund; es wird nichts
    erfunden.

    .PARAMETER Target
    Zielauswahlvertrag aus New-GovernanceTemplateDeploymentTarget.

    .PARAMETER Template
    Der ausgewählte Auswahlkandidat aus Get-GovernanceTemplateDeploymentCandidate.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Ausgeschlossene Member erscheinen mit ihrem tatsächlichen Grund; es wird nichts erfunden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Target,

        [Parameter(Mandatory)]
        [object] $Template
    )

    $title = 'ZIEL'
    $versionText = if ($null -eq $Target.TemplateVersion) { 'Version unbekannt' } else { "v$($Target.TemplateVersion)" }
    $eligible = @(Get-SafeArray -InputObject $Target -Name 'EligibleMembers')
    $excluded = @(Get-SafeArray -InputObject $Target -Name 'ExcludedMembers')

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text "Template: $($Template.DisplayName) | $versionText" -Wrap

    if ([string] $Target.DeploymentScope -eq 'SingleMember') {
        Write-GovernanceMenuLine -Text 'Umfang: Einzelner Member'

        if ($eligible.Count -gt 0) {
            $selectedMember = $eligible[0]
            $memberLabel = if ([string]::IsNullOrWhiteSpace([string] $selectedMember.MemberName)) {
                [string] $selectedMember.MemberTenantFqdn
            }
            else {
                [string] $selectedMember.MemberName
            }

            Write-GovernanceMenuLine -Text "Ziel: $memberLabel" -Wrap
            Write-GovernanceMenuLine -Text "Member-Tenant-ID: $($selectedMember.MemberTenantId)" -Wrap
        }
        else {
            Write-GovernanceMenuLine -Text 'Ziel: Kein bereitstellungsfähiger Member ausgewählt.' -Wrap
        }

        Write-Log -Message ''
        Write-GovernanceCounterLine -Item @(
            "Ausgewählte Member: $($eligible.Count)"
            "Ausgeschlossen: $($excluded.Count)"
        )
    }
    else {
        Write-GovernanceMenuLine -Text 'Umfang: Tenant-Gruppe'
        Write-GovernanceMenuLine -Text (
            "Gruppe: $(Get-GovernanceTenantGroupDisplayName -GroupName ([string] $Target.SelectedTenantGroup)) | " +
            "$($Target.SelectedTenantGroup)"
        ) -Wrap
        Write-Log -Message ''
        Write-GovernanceCounterLine -Item @(
            "Konfigurierte Member: $($eligible.Count + $excluded.Count)"
            "Bereitstellungsfähig: $($eligible.Count)"
            "Ausgeschlossen: $($excluded.Count)"
        )

        # Die bereitstellungsfähigen Member erscheinen mit ihrer exakten Tenant-ID, damit die Identität eindeutig ist.
        if ($eligible.Count -gt 0) {
            Write-Log -Message ''
            Write-GovernanceMenuLine -Text 'ZIEL-MEMBER'
            Write-GovernanceMenuLine -Text '-----------'

            foreach ($entry in $eligible) {
                $label = if ([string]::IsNullOrWhiteSpace([string] $entry.MemberName)) {
                    [string] $entry.MemberTenantFqdn
                }
                else {
                    "$($entry.MemberName) | $($entry.MemberTenantFqdn)"
                }

                Write-GovernanceMenuLine -Text $label -Wrap
                Write-GovernanceMenuLine -Text "Tenant-ID: $($entry.MemberTenantId)" -Wrap
            }
        }
    }

    if ($excluded.Count -gt 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text 'AUSGESCHLOSSENE MEMBER'
        Write-GovernanceMenuLine -Text '----------------------'

        foreach ($entry in $excluded) {
            $label = if ([string]::IsNullOrWhiteSpace([string] $entry.MemberName)) {
                [string] $entry.MemberTenantFqdn
            }
            else {
                "$($entry.MemberName) | $($entry.MemberTenantFqdn)"
            }

            Write-GovernanceMenuLine -Text "$label | $($entry.ExclusionReason)" -Wrap
        }
    }

    if ($eligible.Count -eq 0) {
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text (
            'Es ist kein bereitstellungsfähiges Ziel vorhanden; es wird keine Bereitstellung vorbereitet.'
        ) -Wrap
    }
}

function Show-GovernanceTemplateDeploymentTarget {
    <#
    .SYNOPSIS
    Führt die rein lesende Zielauswahl aus und öffnet danach automatisch den Bereitstellungsplan.

    .DESCRIPTION
    Diese Präsentationsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie bietet zuerst den
    Bereitstellungsumfang mit einem bestimmten Member und den drei konfigurierten Tenant-Gruppen, danach die
    FQDN-Eingabe beziehungsweise die direkte Gruppenauswahl. Nach einer gültigen Zielauswahl erzeugt sie unmittelbar den
    Bereitstellungsplan über Show-GovernanceTemplateDeploymentPlan; es entsteht kein Zwischenbildschirm und keine
    zusätzliche Aktion. Die Funktion verwendet ausschließlich bereits geladene Konfigurations- und Onboarding-Daten und
    ruft weder Microsoft Graph auf noch authentifiziert sie einen Member oder aktiviert eine PIM-Rolle. Es entsteht kein
    Request und keine Beziehung.

    .PARAMETER Template
    Der ausgewählte Auswahlkandidat aus Get-GovernanceTemplateDeploymentCandidate.

    .PARAMETER ConfiguredMember
    Strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember.

    .PARAMETER TenantGroup
    Gruppen aus Get-TenantGroupList.

    .PARAMETER OnboardingCandidate
    Optionaler, bereits ermittelter Onboarding-Zustand. Fehlt er, werden alle Member als nicht verifiziert
    ausgeschlossen.

    .PARAMETER Relationship
    Optionaler, bereits vollständig gelesener Master001-Beziehungsbestand. Fehlt er, bleibt der Onboarding-Zustand
    unverifiziert und die Member werden mit klarem Grund ausgeschlossen.

    .PARAMETER SessionContext
    Optionaler Toolkit-Sitzungskontext. Fehlt ein ausdrücklich übergebener Beziehungsbestand, wird dieser daraus bei
    Bedarf genau einmal gelesen und im Sitzungszwischenspeicher gehalten.

    .PARAMETER HostUi
    Optionale Host-UI für deterministische Offline-Pester-Tests.

    .OUTPUTS
    System.String. Back kehrt zur Template-Auswahl zurück, MainMenu beendet den Ablauf.

    .NOTES
    Die Member-Bewertung entsteht genau einmal je Aufruf; zwischen den Bildschirmen wird nur das Ergebnis
    weitergereicht. Es wird weder das Inventar noch die Konfiguration erneut gelesen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $ConfiguredMember = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $TenantGroup = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $OnboardingCandidate = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Relationship = $null,

        [AllowNull()]
        [object] $SessionContext = $null,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    # Fehlende Member-Tenant-IDs werden über den vorhandenen Sitzungs-Cache aufgelöst; vorhandene IDs bleiben maßgeblich.
    $resolvedMembers = @(Resolve-GovernanceTemplateDeploymentMemberIdentity -ConfiguredMember @($ConfiguredMember))

    # Der autoritative Onboarding-Zustand wird genau einmal je Zielauswahl aus dem vollständigen Master-Beziehungsbestand
    # abgeleitet. Ein ausdrücklich übergebener Zustand hat Vorrang; ein übergebener Sitzungskontext liefert den Bestand
    # bei Bedarf genau einmal aus dem Sitzungszwischenspeicher. Ohne beides bleibt der Zustand unverifiziert.
    # Ein ausdrücklich übergebener leerer Bestand bedeutet NotOnboarded und darf nicht zu $null zusammenfallen.
    $relationshipInventory = $null

    if ($null -ne $Relationship) {
        $relationshipInventory = @($Relationship)
    }
    elseif ($null -ne $SessionContext) {
        $relationshipInventory = @(Get-GovernanceMasterRelationshipInventory -SessionContext $SessionContext)
    }
    $onboardingState = if (@($OnboardingCandidate).Count -gt 0) {
        @($OnboardingCandidate)
    }
    else {
        $onboardingParameters = @{
            ConfiguredMember = $resolvedMembers
            Relationship     = $relationshipInventory
        }
        @(Get-GovernanceTemplateDeploymentOnboardingState @onboardingParameters)
    }
    $evaluationParameters = @{
        ConfiguredMember    = $resolvedMembers
        OnboardingCandidate = $onboardingState
    }
    $evaluatedMembers = @(Get-GovernanceTemplateDeploymentTargetMember @evaluationParameters)

    # Die technische Spur nennt ausschließlich Zähler; sie erscheint nur mit -Diagnostic.
    Write-GovernanceTrace -Category PHASE -Message (
        "Zielauswahl: $(@($evaluatedMembers | Where-Object { $_.Eligible }).Count) geeignet, " +
        "$(@($evaluatedMembers | Where-Object { -not $_.Eligible }).Count) ausgeschlossen"
    )

    while ($true) {
        $scopeParameters = @{
            Template    = $Template
            TenantGroup = @($TenantGroup)
        }
        Write-GovernanceTemplateDeploymentScopeMenu @scopeParameters
        $scope = Read-GovernanceTemplateDeploymentScope -HostUi $HostUi

        if ($scope -eq 'Back') {
            return 'Back'
        }

        $target = $null

        if ($scope -eq 'SingleMember') {
            $fqdnParameters = @{
                ConfiguredMember = $resolvedMembers
                HostUi           = $HostUi
            }
            $fqdnSelection = Read-GovernanceTemplateDeploymentMemberFqdn @fqdnParameters

            if ($fqdnSelection.Decision -ne 'Selected') {
                continue
            }

            # Der eingegebene FQDN ist ausschließlich ein Suchwert. Die Zielidentität ist immer die kanonische
            # Member-Tenant-ID des genau einen aufgelösten konfigurierten Members.
            $selectedTenantId = [string] (Get-SafeProperty -InputObject $fqdnSelection.Member -Name 'MemberTenantId')

            if ([string]::IsNullOrWhiteSpace($selectedTenantId)) {
                $selectedTenantId = [string] (Get-SafeProperty -InputObject $fqdnSelection.Member -Name 'TenantId')
            }

            $targetParameters = @{
                Template               = $Template
                DeploymentScope        = 'SingleMember'
                SelectedMemberTenantId = $selectedTenantId
                Member                 = $evaluatedMembers
            }
            $target = New-GovernanceTemplateDeploymentTarget @targetParameters
        }
        else {
            # Die Nummern 2, 3 und 4 lösen die gewählte Gruppe direkt auf; ein zweiter Gruppenbildschirm entsteht nicht.
            $targetParameters = @{
                Template            = $Template
                DeploymentScope     = 'TenantGroup'
                SelectedTenantGroup = [string] $scope
                Member              = $evaluatedMembers
            }
            $target = New-GovernanceTemplateDeploymentTarget @targetParameters
        }

        # Nach einer gültigen Zielauswahl wird der Bereitstellungsplan unmittelbar erzeugt und angezeigt. Es gibt keinen
        # Zwischenbildschirm und keine ausdrückliche Planaktion mehr; die Bestätigung [F] bleibt der einzige Weg zur
        # Ausführung. Die Zielinformation bleibt dabei vollständig im Zielvertrag erhalten.
        $planParameters = @{
            Target         = $target
            Template       = $Template
            SessionContext = $SessionContext
            HostUi         = $HostUi
        }
        $deploymentOutcome = Show-GovernanceTemplateDeploymentPlan @planParameters

        if ($deploymentOutcome -eq 'MainMenu') {
            return 'MainMenu'
        }
    }
}

function Show-GovernanceTemplateDeploymentPlan {
    <#
    .SYNOPSIS
    Führt die kontrollierte Template-Bereitstellung von der einzigen Plananzeige bis zur Verifikation aus.

    .DESCRIPTION
    Diese Präsentationsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie liest den vollständigen
    Master-Beziehungsbestand genau einmal frisch, prüft den aktuellen Template-Zustand und erzeugt den
    Bereitstellungsplan. Angezeigt und bestätigt wird ausschließlich der vorhandene AKTUALISIERUNGSPLAN der gemeinsamen
    Ausführungsfunktion Invoke-GovernanceMaintenanceUpdateExecution; es entsteht kein zweiter Plan, keine zweite
    Bestätigung und keine doppelte Zählung. Eine eigene Überschrift BEREITSTELLUNG erscheint vor der Bestätigung
    bewusst nicht, weil zu diesem Zeitpunkt noch keine Bereitstellung stattgefunden hat und der AKTUALISIERUNGSPLAN
    Überschrift, Zähler und Bestätigung bereits vollständig trägt. Die Bestätigung erfolgt über
    Read-GovernanceUpdatePlanDecision, sodass nur ein ausdrückliches F/f die Ausführung autorisiert. Die Funktion
    authentifiziert keinen Member und aktiviert keine PIM-Rolle; beides geschieht ausschließlich innerhalb der
    gemeinsamen Ausführungsfunktion und nur für tatsächlich betroffene Member.

    .PARAMETER Target
    Zielauswahlvertrag aus New-GovernanceTemplateDeploymentTarget.

    .PARAMETER Template
    Der ausgewählte Auswahlkandidat aus Get-GovernanceTemplateDeploymentCandidate.

    .PARAMETER SessionContext
    Toolkit-Sitzungskontext mit der aktiven Master001-Sitzung und der Engine.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. MainMenu beendet den Ablauf, Back kehrt zur Zielauswahl zurück.

    .NOTES
    Es entsteht kein zweiter Request-Lebenszyklus. Der bestätigte Umfang wird nie erweitert.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Target,

        [Parameter(Mandatory)]
        [object] $Template,

        [AllowNull()]
        [object] $SessionContext = $null,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    $masterSession = Get-SafeProperty -InputObject $SessionContext -Name 'MasterSession'
    $engine = Get-SafeProperty -InputObject $SessionContext -Name 'Engine'
    $governingTenantFqdn = [string] (Get-SafeProperty -InputObject $SessionContext -Name 'GoverningTenantFqdn')
    $configurationPath = [string] (Get-SafeProperty -InputObject $SessionContext -Name 'ConfigurationPath')

    if ($null -eq $masterSession -or $null -eq $engine) {
        Write-Log -Level WARN -Message (
            'Die kontrollierte Bereitstellung benötigt den bereits authentifizierten Master-Kontext.'
        )
        return 'Back'
    }

    # Frischer Beziehungsbestand: der Sitzungszwischenspeicher der Zielauswahl ist nur für die Zielentdeckung geeignet.
    # Beide Leseoperationen laufen ausdrücklich in der bestehenden Master001-Sitzung.
    $readParameters = @{
        Session     = $masterSession
        ScriptBlock = {
            $relationshipRead = Get-GovernanceCompleteGraphCollection -Uri $script:RelationshipsEndpoint
            $stateParameters = @{
                TemplateId      = [string] $Target.TemplateId
                ExpectedVersion = $Target.TemplateVersion
            }
            $templateState = Get-GovernanceDeploymentTemplateState @stateParameters

            return [pscustomobject]@{
                RelationshipRead = $relationshipRead
                TemplateState    = $templateState
            }
        }
    }
    $readResult = Use-GovernanceSession @readParameters
    $relationshipRead = $readResult.RelationshipRead
    $relationshipInventory = @($relationshipRead.Items | Where-Object { $null -ne $_ })
    $relationshipInventoryComplete = [bool] $relationshipRead.Complete
    $templateState = $readResult.TemplateState
    $planParameters = @{
        MasterSession                 = $masterSession
        GoverningTenantFqdn           = $governingTenantFqdn
        ConfigurationPath             = $configurationPath
        Target                        = $Target
        TemplateState                 = $templateState
        RelationshipInventory         = $relationshipInventory
        RelationshipInventoryComplete = $relationshipInventoryComplete
    }

    # Die Planung liest den aktuellen Governance-Request-Zustand je Member über Get-GovernanceRequest. Diese Funktion
    # prüft über Assert-SessionKind ausdrücklich die aktive Master-Sitzung. Die Planung läuft deshalb vollständig
    # innerhalb der bereits bestehenden Master001-Sitzung; es entsteht keine neue Sitzung, keine erneute Anmeldung und
    # keine erneute PIM-Aktivierung.
    $planReadParameters = @{
        Session     = $masterSession
        ScriptBlock = {
            New-GovernanceDeploymentPlan @planParameters
        }
    }
    $plan = Use-GovernanceSession @planReadParameters

    if (@(Get-SafeArray -InputObject $plan -Name 'BlockingReasons').Count -gt 0) {
        Write-GovernanceDeploymentPlanBlocked -Plan $plan -HostUi $HostUi
        return (Read-GovernanceDeploymentPlanReturn -HostUi $HostUi)
    }

    if ([int] $plan.ExecutableCount -eq 0) {
        Write-GovernanceDeploymentPlanNoAction -HostUi $HostUi
        return (Read-GovernanceDeploymentPlanReturn -HostUi $HostUi)
    }

    $timeoutMinutes = [int] (Get-SafeProperty -InputObject $SessionContext -Name 'TimeoutMinutes' -Default 10)
    $executionParameters = @{
        MasterSession               = $masterSession
        Engine                      = $engine
        GoverningTenantFqdn         = $governingTenantFqdn
        ConfigurationPath           = $configurationPath
        Plan                        = $plan
        TimeoutSeconds              = [Math]::Max(60, $timeoutMinutes * 60)
        HostUi                      = $HostUi
        RoleActivationJustification = [string] (
            Get-SafeProperty -InputObject $SessionContext -Name 'RoleActivationJustification' -Default (
                'Governance-Toolkit: Ausgewähltes Template kontrolliert bereitstellen'
            )
        )
        RoleActivationTicketNumber  = [string] (
            Get-SafeProperty -InputObject $SessionContext -Name 'RoleActivationTicketNumber' -Default ''
        )
        RoleActivationTicketSystem  = [string] (
            Get-SafeProperty -InputObject $SessionContext -Name 'RoleActivationTicketSystem' -Default ''
        )
        RenewExpiringRole           = [bool] (
            Get-SafeProperty -InputObject $SessionContext -Name 'RenewExpiringRole' -Default $false
        )
    }

    # Die gemeinsame Ausführungsfunktion zeigt den AKTUALISIERUNGSPLAN und fordert genau eine Bestätigung [F] an. Der
    # Bereitstellungspfad bestätigt nicht erneut; er reicht das Ergebnis ausschließlich an die Anzeige weiter. Eine
    # eigene Überschrift BEREITSTELLUNG entfällt hier bewusst: Vor der Bestätigung hat keine Bereitstellung
    # stattgefunden, und der AKTUALISIERUNGSPLAN trägt Überschrift, Zähler und Bestätigung bereits vollständig.
    $result = Invoke-GovernanceTemplateDeployment @executionParameters

    # Der tatsächliche Fortschritt wird ausschließlich aus den bereits gesetzten Ergebnisfeldern abgeleitet; es wird
    # keine Aktion behauptet, die nicht stattgefunden hat.
    foreach ($executedPlan in @(Get-SafeArray -InputObject $result -Name 'MemberPlan')) {
        Write-GovernanceDeploymentProgress -MemberPlan $executedPlan
    }

    # Das abgeschlossene Ergebnis bleibt bis zur Rückkehr ins Hauptmenü im Arbeitsspeicher. [D] zeigt die vollständige
    # Evidenz ohne weiteren Graph-Aufruf und ohne erneute Ausführung; [Z] kehrt zur Zusammenfassung zurück.
    while ($true) {
        Write-GovernanceDeploymentResult -Result $result
        Write-Log -Message ''
        Write-GovernanceMenuLine -Text '[D] Ausgabedetails'
        Write-GovernanceMenuLine -Text '[Z] Zurück zum Bereitstellungsumfang'
        Write-GovernanceMenuLine -Text '[H] Hauptmenü'

        while ($true) {
            Write-Log -Symbol Wait -Message 'Auswahl:'
            $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

            if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
                return 'MainMenu'
            }

            if ($answer.Equals('Z', [System.StringComparison]::OrdinalIgnoreCase)) {
                return 'Back'
            }

            if ($answer.Equals('D', [System.StringComparison]::OrdinalIgnoreCase)) {
                Write-GovernanceDeploymentDetails -Result $result
                Write-Log -Message ''
                Write-GovernanceMenuLine -Text '[Z] Zurück zur Übersicht'
                Write-GovernanceMenuLine -Text '[H] Hauptmenü'

                while ($true) {
                    Write-Log -Symbol Wait -Message 'Auswahl:'
                    $detailAnswer = if ($null -eq ($rawDetailAnswer = $ui.ReadLine())) {
                        ''
                    }
                    else {
                        ([string] $rawDetailAnswer).Trim()
                    }

                    if ($detailAnswer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
                        return 'MainMenu'
                    }

                    if ($detailAnswer.Equals('Z', [System.StringComparison]::OrdinalIgnoreCase)) {
                        break
                    }

                    Write-Log -Level WARN -Message 'Bitte [Z] für die Übersicht oder [H] für das Hauptmenü eingeben.'
                }

                break
            }

            Write-Log -Level WARN -Message (
                'Bitte [D] für die Ausgabedetails, [Z] für den Bereitstellungsumfang oder [H] für das Hauptmenü eingeben.'
            )
        }
    }
}

function Write-GovernanceDeploymentPlanBlocked {
    <#
    .SYNOPSIS
    Zeigt den blockierten Bereitstellungsplan und den sicheren Rückweg ohne Bestätigung.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich die
    bereits ermittelten blockierenden Befunde des Plans und bietet keinen Bestätigungsschritt an. Microsoft Graph wird
    nicht aufgerufen und kein Zustand verändert.

    .PARAMETER Plan
    Bereitstellungsplan aus New-GovernanceDeploymentPlan.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Ohne ausführbare Aktion wird nie eine Bestätigung angeboten.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [AllowNull()]
        [object] $HostUi = $null
    )

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text (
        'Der Bereitstellungsplan ist blockiert; es wird kein Request angelegt und kein Member angemeldet.'
    ) -Wrap

    foreach ($blockingReason in @(Get-SafeArray -InputObject $Plan -Name 'BlockingReasons')) {
        Write-GovernanceMenuLine -Text ([string] $blockingReason) -Wrap
    }
}

function Write-GovernanceDeploymentPlanNoAction {
    <#
    .SYNOPSIS
    Zeigt den Hinweis, dass keine ausführbare Bereitstellungsaktion erforderlich ist.

    .DESCRIPTION
    Diese reine Darstellungsfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie zeigt ausschließlich den
    bereits ermittelten Zustand und bietet keinen Bestätigungsschritt an. Microsoft Graph wird nicht aufgerufen und kein
    Zustand verändert.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Ohne ausführbare Aktion wird nie eine Bestätigung angeboten.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    Write-Log -Message ''
    Write-GovernanceMenuLine -Text 'Es ist keine ausführbare Aktion erforderlich.' -Wrap
}

function Read-GovernanceDeploymentPlanReturn {
    <#
    .SYNOPSIS
    Liest den sicheren Rückweg nach einem blockierten oder nicht erforderlichen Bereitstellungsplan.

    .DESCRIPTION
    Diese reine Konsolenfunktion gehört ausschließlich zur sichtbaren Option [2]. Sie bietet ausschließlich [Z] und [H]
    an; eine leere oder ungültige Eingabe wird wiederholt. Microsoft Graph wird nicht aufgerufen und kein Zustand
    verändert.

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Pester-Tests.

    .OUTPUTS
    System.String. Back oder MainMenu.

    .NOTES
    Es wird nie eine Bestätigung angeboten.
    #>
    param(
        [AllowNull()]
        [object] $HostUi = $null
    )

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }
    Write-GovernanceMenuLine -Text '[Z] Zurück zum Bereitstellungsumfang'
    Write-GovernanceMenuLine -Text '[H] Hauptmenü'

    while ($true) {
        Write-Log -Symbol Wait -Message 'Auswahl:'
        $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

        if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
            return 'MainMenu'
        }

        if ($answer.Equals('Z', [System.StringComparison]::OrdinalIgnoreCase)) {
            return 'Back'
        }

        Write-Log -Level WARN -Message 'Bitte [Z] für den Bereitstellungsumfang oder [H] für das Hauptmenü eingeben.'
    }
}

function Get-GovernanceOperationCompletionPresentation {
    <#
    .SYNOPSIS
    Erzeugt Ergebnisbezeichnung und Abschlusszähler für eine sichtbare Menüoperation [1] bis [6].

    .DESCRIPTION
    Diese rein lokale Präsentationsfunktion liest ausschließlich die bereits vom Launcher bereitgestellten
    Ergebnisobjekte und Abschlusszähler. Sie erzeugt keine neuen Fachzustände, ruft Microsoft Graph nicht auf und
    verändert keine Ergebnisobjekte. Je Operation entstehen eine deutsche Ergebnisbezeichnung sowie eine kurze Liste
    aus Pflicht- und optionalen Zählern; optionale Nullzähler werden ausgeblendet, damit keine reine Nullzeile
    entsteht. Sicherheitsrelevante Angaben wie blockierte Elemente, ausstehende Requests, unverifizierte Beendigungen
    und fehlgeschlagene Member bleiben unabhängig von ihrem Wert sichtbar, sobald sie auftreten.

    .PARAMETER Selection
    Sichtbare Menüauswahl 1 bis 6.

    .PARAMETER Outcome
    Vollständiges Ergebnisobjekt des Launchers für die gewählte Operation.

    .OUTPUTS
    PSCustomObject mit Outcome (deutsche Ergebnisbezeichnung) und Summary (Abschlusszähler).

    .NOTES
    Die Funktion bleibt für eine spätere Ausgabedetails-Aktion erweiterbar, weil sie ausschließlich Präsentationsdaten
    aus vorhandenen Feldern ableitet und keine Ergebnisverträge verändert.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [AllowNull()]
        [object] $Outcome
    )

    $read = {
        param([string] $Name, [int] $Default = 0)

        [int] (Get-SafeProperty -InputObject $Outcome -Name $Name -Default $Default)
    }
    $outputItems = @(Get-SafeArray -InputObject $Outcome -Name 'Output')
    $summary = [System.Collections.Generic.List[object]]::new()
    $metric = @{
        Failed    = 0
        Blocked   = 0
        Partial   = 0
        Pending   = 0
        Skipped   = 0
        Succeeded = 0
        NoAction  = 0
        Found     = 0
    }
    $vocabulary = $null

    switch ($Selection) {
        '1' {
            # Onboarding trennt neu onboardete, bereits onboardete, ausstehende, übersprungene und fehlgeschlagene Member.
            $statusCount = {
                param([string] $Status)

                @(
                    $outputItems | Where-Object {
                        [string] (Get-SafeProperty -InputObject $_ -Name 'Status') -eq $Status
                    }
                ).Count
            }
            $onboarded = & $statusCount 'Onboarded'
            $alreadyOnboarded = & $statusCount 'AlreadyOnboarded'
            $pendingOnboarding = & $statusCount 'PendingOnboarding'
            $skippedOnboarding = & $statusCount 'Skipped'
            $failedOnboarding = & $statusCount 'Failed'
            $createdRelationships = 0

            foreach ($onboardingItem in $outputItems) {
                if ([string] (Get-SafeProperty -InputObject $onboardingItem -Name 'Status') -eq 'Onboarded') {
                    $createdRelationships += [int] (
                        Get-SafeProperty -InputObject $onboardingItem -Name 'RelationshipsVerified' -Default 0
                    )
                }
            }

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count $outputItems.Count))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member onboardet' -Count $onboarded -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Bereits onboardet' -Count $alreadyOnboarded -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Beziehungen erstellt' -Count $createdRelationships -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Onboarding ausstehend' -Count $pendingOnboarding -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Übersprungen' -Count $skippedOnboarding -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Fehlgeschlagen' -Count $failedOnboarding -Optional))
            $metric.Succeeded = $onboarded
            $metric.NoAction = $alreadyOnboarded
            $metric.Pending = $pendingOnboarding
            $metric.Skipped = $skippedOnboarding
            $metric.Failed = $failedOnboarding
            $metric.Found = $outputItems.Count
        }
        '2' {
            # Das Template-Inventar zählt ausschließlich die bereits klassifizierten Template-Zustände.
            $stateCount = {
                param([string] $State)

                @(
                    $outputItems | Where-Object {
                        [string] (Get-SafeProperty -InputObject $_ -Name 'TemplateManagementState') -eq $State
                    }
                ).Count
            }
            $managedTemplates = & $stateCount 'ManagedTemplate'
            $untrackedTemplates = & $stateCount 'UntrackedTemplate'
            $defaultTemplates = & $stateCount 'DefaultTemplate'
            $malformedTemplates = & $stateCount 'MalformedManagedTemplate'
            $unknownTemplates = & $stateCount 'UnknownTemplateData'

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Templates gefunden' -Count $outputItems.Count))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Verwaltet' -Count $managedTemplates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Nicht nachverfolgt' -Count $untrackedTemplates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'System' -Count $defaultTemplates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Fehlerhafte Daten' -Count ($malformedTemplates + $unknownTemplates) -Optional))
            $metric.Succeeded = $outputItems.Count
            $metric.Found = $outputItems.Count
        }
        '3' {
            # Beziehungen trennen Beziehungszahl, konfigurierte Member und nicht konfigurierte Tenants strikt.
            $configuredTenantIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $unconfiguredTenantIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $ambiguousTenantIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

            foreach ($relationshipItem in $outputItems) {
                $governedTenantId = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'GovernedTenantId')

                if ([string]::IsNullOrWhiteSpace($governedTenantId)) {
                    continue
                }

                $configurationState = [string] (
                    Get-SafeProperty -InputObject $relationshipItem -Name 'MemberConfigurationState'
                )

                switch ($configurationState) {
                    'Nicht konfiguriert' { $null = $unconfiguredTenantIds.Add($governedTenantId) }
                    'Mehrdeutig' { $null = $ambiguousTenantIds.Add($governedTenantId) }
                    default { $null = $configuredTenantIds.Add($governedTenantId) }
                }
            }

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Beziehungen gefunden' -Count $outputItems.Count))

            if ($null -eq (Get-SafeProperty -InputObject $Outcome -Name 'SelectedMember')) {
                $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Konfigurierte Tenants' -Count $configuredTenantIds.Count -Optional))
                $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Nicht konfigurierte Tenants' -Count $unconfiguredTenantIds.Count -Optional))
            }

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Mehrdeutige Tenants' -Count $ambiguousTenantIds.Count -Optional))
            $metric.Succeeded = $outputItems.Count
            $metric.Found = $outputItems.Count
        }
        '4' {
            # Der Abschlussblock fasst nur den Vorgang zusammen; die Vergleichsbefunde erklärt bereits der kompakte
            # Vergleichsbericht. Deshalb erscheint hier ausschließlich die Zahl der geprüften Member und kein
            # Klassifikationszähler, der den Vergleichsbericht wiederholen würde.
            $processedMembers = & $read 'ProcessedMembers' $outputItems.Count
            $actionableMembers = & $read 'ActionableMembers'
            $pendingOnboarding = & $read 'PendingOnboardingMembers'
            $failedMembers = & $read 'FailedMembers'

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count $processedMembers))
            $metric.Succeeded = $actionableMembers
            $metric.NoAction = [Math]::Max(0, $processedMembers - $actionableMembers - $failedMembers)
            $metric.Pending = $pendingOnboarding
            $metric.Failed = $failedMembers
            $metric.Found = $processedMembers
            $vocabulary = @{
                NoAction = 'Keine Abweichungen'
                Success  = 'Handlungsbedarf'
            }
        }
        '5' {
            # Der Update-Abschluss trennt aktualisierte, aktuelle, teilweise, ausstehende, blockierte und fehlerhafte Arbeit.
            $processedMembers = & $read 'ProcessedMembers' $outputItems.Count
            $updatedMembers = & $read 'UpdatedMembers'
            $currentMembers = & $read 'CurrentMembers'
            $partiallyUpdatedMembers = & $read 'PartiallyUpdatedMembers'
            $pendingApprovalMembers = & $read 'PendingApprovalMembers'
            $skippedMembers = & $read 'SkippedMembers'
            $blockedMembers = & $read 'BlockedMembers'
            $blockedItems = & $read 'BlockedItems'
            $excludedItems = & $read 'ExcludedItems'
            $failedMembers = & $read 'FailedMembers'
            $requestsStillPending = & $read 'RequestsStillPending'
            $verifiedRelationships = & $read 'RelationshipsVerified'

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count $processedMembers))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member aktualisiert' -Count $updatedMembers -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Bereits aktuell' -Count $currentMembers -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Teilweise aktualisiert' -Count $partiallyUpdatedMembers -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Beziehungen aktualisiert' -Count $verifiedRelationships -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Offene Requests' -Count $requestsStillPending -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Blockierte Elemente' -Count $blockedItems -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Ausgeschlossene Elemente' -Count $excludedItems -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Fehlgeschlagene Member' -Count $failedMembers -Optional))
            $metric.Succeeded = $updatedMembers
            $metric.NoAction = $currentMembers
            $metric.Partial = $partiallyUpdatedMembers
            $metric.Pending = $pendingApprovalMembers + $requestsStillPending
            $metric.Blocked = $blockedMembers + $blockedItems
            $metric.Skipped = $skippedMembers
            $metric.Failed = $failedMembers
            $metric.Found = $processedMembers
        }
        '6' {
            # Nur streng verifizierte Beendigungen zählen als beendet; unverifizierte PATCH-Ergebnisse bleiben getrennt.
            $processedMembers = & $read 'ProcessedMembers' $outputItems.Count
            $cleanedMembers = & $read 'CleanedMembers'
            $partiallyCleanedMembers = & $read 'PartiallyCleanedMembers'
            $terminatedRelationships = & $read 'TerminatedRelationships'
            $declinedCandidates = & $read 'DeclinedCandidates'
            $blockedItems = & $read 'BlockedItems'
            $stateChangedCandidates = & $read 'StateChangedCandidates'
            $unverifiedTerminations = & $read 'UnverifiedTerminations'
            $failedCandidates = & $read 'FailedCandidates'
            $notAttemptedCandidates = & $read 'NotAttemptedCandidates'
            $membersWithoutCandidates = & $read 'MembersWithoutCandidates'

            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count $processedMembers))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Member bereinigt' -Count $cleanedMembers -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Teilweise bereinigt' -Count $partiallyCleanedMembers -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Beziehungen beendet' -Count $terminatedRelationships -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Beendigungen nicht verifiziert' -Count $unverifiedTerminations -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Abgelehnte Kandidaten' -Count $declinedCandidates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Status geändert' -Count $stateChangedCandidates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Blockierte Elemente' -Count $blockedItems -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Fehlgeschlagene Kandidaten' -Count $failedCandidates -Optional))
            $summary.Add((Format-GovernanceCompletionSummaryItem -Label 'Nicht versucht' -Count $notAttemptedCandidates -Optional))
            $metric.Succeeded = $cleanedMembers
            $metric.NoAction = $membersWithoutCandidates
            $metric.Partial = $partiallyCleanedMembers + $unverifiedTerminations
            $metric.Blocked = $blockedItems
            $metric.Skipped = $declinedCandidates + $stateChangedCandidates + $notAttemptedCandidates
            $metric.Failed = $failedCandidates
            $metric.Found = $processedMembers
            $vocabulary = @{
                NoAction = 'Keine Bereinigung erforderlich'
            }
        }
        default {
            return $null
        }
    }

    return [pscustomobject]@{
        Outcome = Get-GovernanceCompletionOutcome -Metric $metric -Vocabulary $vocabulary
        Summary = [object[]] $summary.ToArray()
    }
}

function Write-GovernanceDetailHeading {
    <#
    .SYNOPSIS
    Schreibt eine Abschnittsüberschrift der interaktiven Ausgabedetails-Ansicht mit Unterstreichung.

    .DESCRIPTION
    Diese reine Darstellungsfunktion kapselt die wiederkehrende Form einer Detailabschnittsüberschrift. Sie schreibt
    eine Leerzeile, den Titel und die gleich lange Unterstreichung über Write-Log. Sie ruft Microsoft Graph nicht auf,
    verändert keine Ergebnisobjekte und berechnet keine Zähler.

    .PARAMETER Title
    Der anzuzeigende Abschnittstitel.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Unterstreichungslänge folgt ausschließlich der Titellänge; der Titel wird nie gekürzt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title
    )

    Write-Log -Message ''
    Write-Log -Wrap -Message $Title
    Write-Log -Wrap -Message ('-' * $Title.Length)
}

function Write-GovernanceDetailField {
    <#
    .SYNOPSIS
    Schreibt eine eingerückte Detailzeile der Ausgabedetails-Ansicht mit deutschem Feldlabel.

    .DESCRIPTION
    Diese reine Darstellungsfunktion formatiert ein Feld als "Label: Wert" und schreibt es eingerückt und umbruchfähig
    über Write-Log. Sie verwendet ausschließlich bereits vorhandene Werte, leitet nichts ab und ruft Microsoft Graph
    nicht auf.

    .PARAMETER Label
    Deutsches Feldlabel.

    .PARAMETER Value
    Bereits ermittelter Wert; darf leer sein.

    .PARAMETER Indent
    Einrückungsstufe (0 bis 4).

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Leere Werte werden nicht ausgeblendet, damit fehlende Angaben erkennbar bleiben.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Label,

        [AllowNull()]
        [AllowEmptyString()]
        [object] $Value,

        [ValidateRange(0, 4)]
        [int] $Indent = 1
    )

    # Die hängende Einrückung folgt der Labellänge, bleibt aber im zulässigen Bereich von Write-Log (0 bis 20).
    $wrapIndent = [Math]::Min(20, $Label.Length + 2)
    Write-Log -Indent $Indent -Wrap -WrapIndent $wrapIndent -Message "${Label}: $([string] $Value)"
}

function Write-GovernanceOnboardingDetails {
    <#
    .SYNOPSIS
    Rendert die Ausgabedetails der sichtbaren Option [1] aus den bereits vorhandenen Onboarding-Ergebnissen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion liest ausschließlich die strukturierten Onboarding-Ergebnisse aus
    Invoke-GovernanceTenantOnboarding.ps1. Je Member erscheinen Identität, Tenant-ID, Onboarding-Zustand, Einladung,
    erwartete und verifizierte Beziehungen, gefundene, erstellte und angenommene Requests, ausstehende Arbeit sowie
    Grund beziehungsweise Fehler. Fehlende IDs werden nie erfunden; nicht vorhandene Angaben erscheinen als
    "Nicht verfügbar". Die Funktion ruft Microsoft Graph nicht auf, authentifiziert keinen Member und verändert keine
    Ergebnisobjekte.

    .PARAMETER Result
    Strukturierte Onboarding-Ergebnisse des abgeschlossenen Vorgangs.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Reihenfolge folgt der bereits ermittelten Ergebnisfolge; es wird nicht neu sortiert.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })

    if ($items.Count -eq 0) {
        Write-Log -Wrap -Message 'Keine Onboarding-Ergebnisse vorhanden.'
        return
    }

    for ($index = 0; $index -lt $items.Count; $index++) {
        $item = $items[$index]
        $memberName = ([string] (Get-SafeProperty -InputObject $item -Name 'MemberName')).Trim()
        $memberFqdn = ([string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantFqdn')).Trim()
        $memberTenantId = ([string] (Get-SafeProperty -InputObject $item -Name 'MemberTenantId')).Trim()
        $status = [string] (Get-SafeProperty -InputObject $item -Name 'Status')
        $identity = if (
            -not [string]::IsNullOrWhiteSpace($memberName) -and
            -not [string]::Equals($memberName, $memberFqdn, [System.StringComparison]::OrdinalIgnoreCase)
        ) {
            "$memberName | $memberFqdn"
        }
        else {
            $memberFqdn
        }

        Write-GovernanceDetailHeading -Title "[$($index + 1)] $identity | $status"
        Write-GovernanceDetailField -Label 'Tenant-ID' -Value $(if ([string]::IsNullOrWhiteSpace($memberTenantId)) { 'Nicht verfügbar' } else { $memberTenantId })

        $invitationId = ([string] (Get-SafeProperty -InputObject $item -Name 'InvitationId')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($invitationId)) {
            $invitationText = $invitationId

            if ([bool] (Get-SafeProperty -InputObject $item -Name 'InvitationCreated' -Default $false)) {
                $invitationText += ' | neu erstellt'
            }
            elseif ([bool] (Get-SafeProperty -InputObject $item -Name 'InvitationReused' -Default $false)) {
                $invitationText += ' | wiederverwendet'
            }

            Write-GovernanceDetailField -Label 'Einladung' -Value $invitationText
        }

        Write-GovernanceCounterLine -Indent 1 -Item @(
            "Erwartete Beziehungen: $([int] (Get-SafeProperty -InputObject $item -Name 'RelationshipsExpected' -Default 0))"
            "Verifizierte Beziehungen: $([int] (Get-SafeProperty -InputObject $item -Name 'RelationshipsVerified' -Default 0))"
        )
        Write-GovernanceCounterLine -Indent 1 -Item @(
            "Requests gefunden: $([int] (Get-SafeProperty -InputObject $item -Name 'InitialRequestsFound' -Default 0))"
            "Requests erstellt: $([int] (Get-SafeProperty -InputObject $item -Name 'InitialRequestsCreated' -Default 0))"
            "Requests angenommen: $([int] (Get-SafeProperty -InputObject $item -Name 'RequestsAccepted' -Default 0))"
        )
        Write-GovernanceCounterLine -Indent 1 -Item @(
            "Requests übersprungen: $([int] (Get-SafeProperty -InputObject $item -Name 'RequestsSkipped' -Default 0))"
            "Requests fehlgeschlagen: $([int] (Get-SafeProperty -InputObject $item -Name 'RequestsFailed' -Default 0))"
        )

        $reason = ([string] (Get-SafeProperty -InputObject $item -Name 'Reason')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($reason)) {
            Write-GovernanceDetailField -Label 'Grund' -Value $reason
        }

        $errorText = ([string] (Get-SafeProperty -InputObject $item -Name 'Error')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($errorText)) {
            Write-GovernanceDetailField -Label 'Fehler' -Value (Protect-SensitiveText -Value $errorText)
        }

        $authenticationIdentity = ([string] (Get-SafeProperty -InputObject $item -Name 'AuthenticationIdentity')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($authenticationIdentity)) {
            Write-GovernanceDetailField -Label 'Member-Konto' -Value $authenticationIdentity
        }

        foreach ($diagnosticText in @(Get-SafeArray -InputObject $item -Name 'Diagnostics')) {
            Write-GovernanceDetailField -Label 'Diagnose' -Value ([string] $diagnosticText)
        }
    }
}

function Write-GovernanceTemplateInventoryDetails {
    <#
    .SYNOPSIS
    Rendert die Ausgabedetails der sichtbaren Option [2] über den vorhandenen Detailrenderer der Template-Liste.

    .DESCRIPTION
    Diese reine Darstellungsfunktion übergibt die bereits gelesenen Template-Objekte an
    Write-GovernanceTemplateList mit -Detailed. Dadurch erscheinen vollständige Rollen-, Gruppen-, Anwendungs- und
    Berechtigungsinformationen einschließlich der Klassifikationsdiagnosen, ohne dass Templates erneut gelesen werden.
    Die bestehende Reihenfolge und die vollständigen Template-Zustände bleiben unverändert. Die Funktion ruft
    Microsoft Graph nicht auf und verändert keine Template-Objekte.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des abgefragten Master001-Tenants.

    .PARAMETER Template
    Die bereits gelesenen Template-Objekte des abgeschlossenen Vorgangs.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Es wird bewusst kein zweiter Detailrenderer eingeführt; die vorhandene Funktion bleibt die einzige Quelle.
    #>
    param(
        [AllowEmptyString()]
        [string] $GoverningTenantFqdn = '',

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Template = @()
    )

    $items = @($Template | Where-Object { $null -ne $_ })

    if ($items.Count -eq 0) {
        Write-Log -Wrap -Message 'Keine Templates im abgeschlossenen Inventar vorhanden.'
        return
    }

    # Der Master-FQDN stammt aus den Präsentationsmetadaten des Launchers. Fehlt er, bleibt die Inventarliste nutzbar,
    # ohne einen Tenant zu erfinden.
    $masterText = if ([string]::IsNullOrWhiteSpace($GoverningTenantFqdn)) { 'nicht verfügbar' } else { $GoverningTenantFqdn }
    $listParameters = @{
        GoverningTenantFqdn = $masterText
        Template            = $items
        Scope               = 'All'
        Detailed            = $true
    }
    Write-GovernanceTemplateList @listParameters
}

function Write-GovernanceRelationshipInventoryDetails {
    <#
    .SYNOPSIS
    Rendert die Ausgabedetails der sichtbaren Option [3] über den vorhandenen Beziehungsinventar-Renderer.

    .DESCRIPTION
    Diese reine Darstellungsfunktion übergibt die bereits normalisierten Beziehungsinventarobjekte an
    Write-GovernanceRelationshipInventory. Dadurch erscheinen konfigurierte und nicht konfigurierte Tenants, Member-Name
    und FQDN, governedTenantId, Beziehungs-ID, Template-Name und -ID, Template-Einstufung, Version, Status, createdType,
    Erstellzeit, Systembeziehungs-Kennzeichen und die relevanten Diagnosen. Umfang und Statusfilter des abgeschlossenen
    Vorgangs bleiben unverändert. Die Funktion ruft Microsoft Graph nicht auf und verändert keine Ergebnisobjekte.

    .PARAMETER Member
    Geordnete konfigurierte Member-Metadaten des abgeschlossenen Vorgangs.

    .PARAMETER SelectedMember
    Optional genau ein ausgewähltes Member-Metadatenobjekt.

    .PARAMETER RelationshipStatus
    Wirksamer Statusfilter Active, Terminated oder All.

    .PARAMETER Relationship
    Normalisierte Inventarobjekte des abgeschlossenen Vorgangs.

    .PARAMETER Scope
    Wirksamer Beziehungsumfang AllInMaster, ConfiguredMembers oder OneMember.

    .PARAMETER Inventory
    Optionales gemeinsames Live-Inventar für Vollständigkeitsdiagnosen.

    .PARAMETER UnresolvedMembers
    Konfigurierte Member, deren Tenant-ID nicht aufgelöst werden konnte.

    .PARAMETER AmbiguousMembers
    Mehrdeutige Member-Konfigurationen.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Es wird bewusst kein zweiter Detailrenderer eingeführt; die vorhandene Funktion bleibt die einzige Quelle.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Member = @(),

        [AllowNull()]
        [object] $SelectedMember = $null,

        [ValidateSet('Active', 'Terminated', 'All')]
        [string] $RelationshipStatus = 'Active',

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Relationship = @(),

        [ValidateSet('AllInMaster', 'ConfiguredMembers', 'OneMember')]
        [string] $Scope = 'AllInMaster',

        [AllowNull()]
        [object] $Inventory = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $UnresolvedMembers = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $AmbiguousMembers = @()
    )

    $inventoryParameters = @{
        Member             = @($Member)
        RelationshipStatus = $RelationshipStatus
        Relationship       = @($Relationship)
        Scope              = $Scope
        UnresolvedMembers  = @($UnresolvedMembers)
        AmbiguousMembers   = @($AmbiguousMembers)
    }

    if ($null -ne $SelectedMember) {
        $inventoryParameters.SelectedMember = $SelectedMember
    }

    if ($null -ne $Inventory) {
        $inventoryParameters.Inventory = $Inventory
    }

    Write-GovernanceRelationshipInventory @inventoryParameters
}

function Write-GovernanceComparisonDetails {
    <#
    .SYNOPSIS
    Rendert die zustandsbewussten Ausgabedetails der sichtbaren Option [4] aus den bereits bewerteten Ergebnissen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion liest ausschließlich die strukturierten Bewertungsergebnisse aus
    Invoke-GovernanceMaintenanceAssessment. Je Member erscheinen die konfigurierte Identität, die immer sichtbaren
    Zähler Current, Missing und Stale sowie ausschließlich die tatsächlich belegten Zustandsgruppen: aktuelle, veraltete
    und fehlende Beziehungen, ausstehende Requests, verwaiste, leere und gruppenfremde Beziehungen, doppelte
    Beziehungen, unklare Requestzustände, nicht verfügbare Daten und sonstige Hinweise. Historische Requests werden als
    statusbewusste Zähler je Template zusammengefasst; vollständige Request-ID-Listen erscheinen nicht mehr. Nach den
    Memberabschnitten folgt der Abschnitt der nicht konfigurierten Tenants mit Identität, Konfigurationszustand,
    Beziehungszahl und je Beziehung Template-ID, Template-Name, Version, Einstufung, Existenz, Status, CreatedType und
    Systembeziehungsmerkmal. Die Funktion klassifiziert nicht neu, verändert keine Bewertung, authentifiziert keinen
    Member und ruft Microsoft Graph nicht auf.

    .PARAMETER Result
    Erweiterte Vergleichsergebnisse des abgeschlossenen Vorgangs.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Gruppenzuordnung folgt ausschließlich den strukturierten Feldern RelationshipState, RequestState,
    DuplicateActiveRelationships und TemplateEmpty. Template-Namen und Anzeigepositionen entscheiden nie über die Gruppe.
    Leere Gruppen und Nullzähler erscheinen nicht; die vollständigen Zähler und Request-IDs bleiben in den strukturierten
    Ergebnissen erhalten. Der Tenant-Abschnitt liest den autoritativen Befund genau einmal und zeigt weder
    OriginalObject noch Graph-Rohdaten.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })

    if ($items.Count -eq 0) {
        Write-Log -Wrap -Message 'Keine Vergleichsergebnisse vorhanden.'
        return
    }

    # Der Versionspfeil folgt der vorhandenen Konsolenkonvention aus Write-GovernanceMaintenanceUpdatePlan.
    $versionArrow = if ((Get-ConsoleStyle).Unicode) { [string] [char] 0x2192 } else { '->' }

    # Reine Lesehilfen: Sie formatieren ausschließlich bereits vorhandene Ergebnisfelder und leiten nichts ab.
    $formatVersion = {
        param(
            [AllowNull()]
            [object] $Value
        )

        if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
            return ''
        }

        return "v$([string] $Value)"
    }
    $formatItemLine = {
        param(
            [string] $Label,

            [AllowEmptyString()]
            [string] $VersionText,

            [AllowEmptyString()]
            [string] $StateText
        )

        $lineParts = [System.Collections.Generic.List[string]]::new()
        $lineParts.Add($Label)

        if (-not [string]::IsNullOrWhiteSpace($VersionText)) {
            $lineParts.Add($VersionText)
        }

        if (-not [string]::IsNullOrWhiteSpace($StateText)) {
            $lineParts.Add($StateText)
        }

        return ($lineParts.ToArray() -join ' | ')
    }
    $firstValue = {
        param(
            [AllowNull()]
            [AllowEmptyCollection()]
            [object[]] $Value
        )

        foreach ($entry in @($Value)) {
            if (-not [string]::IsNullOrWhiteSpace([string] $entry)) {
                return [string] $entry
            }
        }

        return ''
    }
    $joinValues = {
        param(
            [AllowNull()]
            [AllowEmptyCollection()]
            [object[]] $Value
        )

        return (@($Value | ForEach-Object { [string] $_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ', ')
    }

    # Der kanonische Requeststatus stammt aus ConvertTo-GovernanceRequestObject; Status bleibt der Rückfallwert.
    $getRequestStatus = {
        param(
            [AllowNull()]
            [object] $Request
        )

        $status = [string] (Get-SafeProperty -InputObject $Request -Name 'RequestStatus')

        if ([string]::IsNullOrWhiteSpace($status)) {
            $status = [string] (Get-SafeProperty -InputObject $Request -Name 'Status')
        }

        return $status.Trim().ToLowerInvariant()
    }

    # Gemeinsame Darstellung eines Ausnahmebefunds. Sie zeigt ausschließlich vorhandene Felder und wiederholt weder die
    # Member-Identität noch den Template-Namen.
    $writeFinding = {
        param(
            [Parameter(Mandatory)]
            [object] $Assessment,

            [Parameter(Mandatory)]
            [string] $StateText,

            [AllowEmptyString()]
            [string] $VersionText = '',

            [switch] $ShowTemplateId,

            [switch] $ShowRelationshipIds,

            [switch] $ShowPendingRequestIds
        )

        Write-Log -Wrap -Message (
            & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $Assessment) $VersionText $StateText
        )
        $templateId = ([string] (Get-SafeProperty -InputObject $Assessment -Name 'TemplateId')).Trim()

        if ($ShowTemplateId -and -not [string]::IsNullOrWhiteSpace($templateId)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Template-ID' -Value $templateId
        }

        if ($ShowRelationshipIds) {
            $relationshipIds = & $joinValues @(
                Get-SafeArray -InputObject $Assessment -Name 'RelationshipIds'
            )

            if (-not [string]::IsNullOrWhiteSpace($relationshipIds)) {
                Write-GovernanceDetailField -Indent 1 -Label 'Beziehungs-IDs' -Value $relationshipIds
            }
        }

        if ($ShowPendingRequestIds) {
            $pendingRequestIds = & $joinValues @(
                Get-SafeArray -InputObject $Assessment -Name 'PendingRequestIds'
            )

            if (-not [string]::IsNullOrWhiteSpace($pendingRequestIds)) {
                Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $pendingRequestIds
            }
        }

        $reason = ([string] (Get-SafeProperty -InputObject $Assessment -Name 'ClassificationReason')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($reason)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Grund' -Value $reason
        }

        foreach ($diagnosticText in @(Get-SafeArray -InputObject $Assessment -Name 'Diagnostics')) {
            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $diagnosticText)
        }
    }

    # Klassifikation und Wartungszulässigkeit eines nicht nachverfolgten Templates. Die Felder stammen ausschließlich aus
    # dem strukturierten Assessment; es wird nichts abgeleitet und nichts ergänzt.
    $writeTemplateClassification = {
        param(
            [AllowNull()]
            [object] $Assessment
        )

        $managementState = [string] (
            Get-SafeProperty -InputObject $Assessment -Name 'TemplateManagementState'
        )

        if ([string]::IsNullOrWhiteSpace($managementState)) {
            return
        }

        Write-GovernanceDetailField -Indent 1 -Label 'Template-Klassifikation' -Value $managementState

        if ($managementState -ne 'UntrackedTemplate') {
            return
        }

        $maintenanceEligible = Get-SafeProperty -InputObject $Assessment -Name 'MaintenanceEligible'

        if ($null -ne $maintenanceEligible) {
            $eligibilityText = 'Nein'

            if ([bool] $maintenanceEligible) {
                $eligibilityText = 'Ja'
            }

            Write-GovernanceDetailField -Indent 1 -Label 'Wartungszulässig' -Value $eligibilityText
        }

        # Nicht nachverfolgte Templates durchlaufen denselben Wartungslebenszyklus wie verwaltete Templates.
        Write-GovernanceDetailField -Indent 1 -Label 'Ausführung über [5]' -Value 'Gleicher Wartungslebenszyklus'

        foreach ($blockingReason in @(Get-SafeArray -InputObject $Assessment -Name 'MaintenanceBlockingReasons')) {
            Write-GovernanceDetailField -Indent 1 -Label 'Zulässigkeitsgrund' -Value ([string] $blockingReason)
        }
    }

    for ($memberIndex = 0; $memberIndex -lt $items.Count; $memberIndex++) {
        $member = $items[$memberIndex]
        $assessmentState = [string] (Get-SafeProperty -InputObject $member -Name 'AssessmentState')
        $counts = Get-SafeProperty -InputObject $member -Name 'Counts'
        $assessments = @(Get-SafeArray -InputObject $member -Name 'Assessments')

        if ($null -eq $counts) {
            $counts = Get-GovernanceComparisonCounts -Assessment $assessments
        }

        Write-Log -Message ''
        Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $member)

        # Der Bewertungszustand erscheint nur, wenn er nicht dem regulären Wartungsvergleich entspricht; bei Maintenance
        # tragen die Zähler und Gruppen die Aussage bereits vollständig.
        if (-not [string]::IsNullOrWhiteSpace($assessmentState) -and $assessmentState -ne 'Maintenance') {
            Write-Log -Wrap -Message "Status: $assessmentState"
        }

        # Current, Missing und Stale sind immer sichtbar; alle weiteren Zähler nur bei echtem Befund.
        $counterItems = [System.Collections.Generic.List[string]]::new()
        $counterItems.AddRange([string[]] @(
                "Current: $([int] (Get-SafeProperty -InputObject $counts -Name 'Current' -Default 0))"
                "Missing: $([int] (Get-SafeProperty -InputObject $counts -Name 'Missing' -Default 0))"
                "Stale: $([int] (Get-SafeProperty -InputObject $counts -Name 'Stale' -Default 0))"
            ))

        foreach ($optionalCounter in @(
                @{ Label = 'PendingRequest'; Name = 'PendingRequest' }
                @{ Label = 'Orphan'; Name = 'Orphan' }
                @{ Label = 'Empty'; Name = 'Empty' }
                @{ Label = 'OtherGroup'; Name = 'OtherGroup' }
                @{ Label = 'Doppelte Beziehungen'; Name = 'DuplicateRelationships' }
                @{ Label = 'Doppelte Requests'; Name = 'DuplicateRequests' }
                @{ Label = 'Unklarer Requeststatus'; Name = 'UnknownRequest' }
                @{ Label = 'Daten nicht verfügbar'; Name = 'DataUnavailable' }
            )) {
            $counterValue = [int] (Get-SafeProperty -InputObject $counts -Name $optionalCounter.Name -Default 0)

            if ($counterValue -gt 0) {
                $counterItems.Add("$($optionalCounter.Label): $counterValue")
            }
        }

        Write-GovernanceCounterLine -Item $counterItems.ToArray()

        $assessmentReason = ([string] (Get-SafeProperty -InputObject $member -Name 'AssessmentReason')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($assessmentReason)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Bewertungsgrund' -Value $assessmentReason
        }

        $memberError = ([string] (Get-SafeProperty -InputObject $member -Name 'Error')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($memberError)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Fehler' -Value (Protect-SensitiveText -Value $memberError)
        }

        # Jede Bewertung gehört genau einer Beziehungsgruppe. Requestzustand und Duplikate sind orthogonal dazu und
        # erhalten eigene Gruppen, weil sie eine andere Frage beantworten.
        $buckets = [ordered]@{
            Current         = [System.Collections.Generic.List[object]]::new()
            Stale           = [System.Collections.Generic.List[object]]::new()
            Missing         = [System.Collections.Generic.List[object]]::new()
            Pending         = [System.Collections.Generic.List[object]]::new()
            Orphan          = [System.Collections.Generic.List[object]]::new()
            Empty           = [System.Collections.Generic.List[object]]::new()
            OtherGroup      = [System.Collections.Generic.List[object]]::new()
            Duplicate       = [System.Collections.Generic.List[object]]::new()
            UnknownRequest  = [System.Collections.Generic.List[object]]::new()
            DataUnavailable = [System.Collections.Generic.List[object]]::new()
            Advisory        = [System.Collections.Generic.List[object]]::new()
        }

        foreach ($assessment in $assessments) {
            $relationshipState = [string] (Get-SafeProperty -InputObject $assessment -Name 'RelationshipState')
            $requestState = [string] (Get-SafeProperty -InputObject $assessment -Name 'RequestState')
            $templateEmpty = [bool] (Get-SafeProperty -InputObject $assessment -Name 'TemplateEmpty' -Default $false)
            $duplicateActive = [bool] (
                Get-SafeProperty -InputObject $assessment -Name 'DuplicateActiveRelationships' -Default $false
            )

            switch ($relationshipState) {
                'Current' { $buckets.Current.Add($assessment) }
                'Stale' { $buckets.Stale.Add($assessment) }
                'Missing' {
                    # Ein leeres Template ohne Beziehung benötigt keinen Request und ist kein Fehlbefund.
                    if ($templateEmpty) {
                        $buckets.Advisory.Add($assessment)
                    }
                    else {
                        $buckets.Missing.Add($assessment)
                    }
                }                'Orphan' { $buckets.Orphan.Add($assessment) }
                'Empty' { $buckets.Empty.Add($assessment) }
                'OtherGroup' { $buckets.OtherGroup.Add($assessment) }
                'DataUnavailable' { $buckets.DataUnavailable.Add($assessment) }
                default { $buckets.Advisory.Add($assessment) }
            }

            if ($requestState -in @('Pending', 'DuplicatePending')) {
                $buckets.Pending.Add($assessment)
            }
            elseif ($requestState -eq 'Unknown') {
                $buckets.UnknownRequest.Add($assessment)
            }

            if ($duplicateActive) {
                $buckets.Duplicate.Add($assessment)
            }
        }

        if ($buckets.Current.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AKTUELLE BEZIEHUNGEN'

            foreach ($currentAssessment in $buckets.Current) {
                $currentVersionText = & $formatVersion (
                    Get-SafeProperty -InputObject $currentAssessment -Name 'DesiredTemplateVersion'
                )

                if ([string]::IsNullOrWhiteSpace($currentVersionText)) {
                    $currentVersionText = 'Version unbekannt'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $currentAssessment) $currentVersionText 'Current'
                )
                $currentRelationshipId = & $firstValue @(
                    Get-SafeArray -InputObject $currentAssessment -Name 'RelationshipIds'
                )

                if (-not [string]::IsNullOrWhiteSpace($currentRelationshipId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value $currentRelationshipId
                }

                & $writeTemplateClassification $currentAssessment
            }
        }

        if ($buckets.Stale.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'VERALTETE BEZIEHUNGEN'

            foreach ($staleAssessment in $buckets.Stale) {
                $staleVersionText = & $formatVersion (
                    Get-SafeProperty -InputObject $staleAssessment -Name 'CurrentRelationshipVersion'
                )
                $staleTargetText = & $formatVersion (
                    Get-SafeProperty -InputObject $staleAssessment -Name 'DesiredTemplateVersion'
                )

                if ([string]::IsNullOrWhiteSpace($staleTargetText)) {
                    $staleTargetText = 'Version unbekannt'
                }

                $staleTransitionText = if ([string]::IsNullOrWhiteSpace($staleVersionText)) {
                    $staleTargetText
                }
                else {
                    "$staleVersionText $versionArrow $staleTargetText"
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $staleAssessment) $staleTransitionText 'Stale'
                )
                $staleRelationshipIds = & $joinValues @(
                    Get-SafeArray -InputObject $staleAssessment -Name 'RelationshipIds'
                )

                if (-not [string]::IsNullOrWhiteSpace($staleRelationshipIds)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value $staleRelationshipIds
                }

                $staleTemplateId = ([string] (Get-SafeProperty -InputObject $staleAssessment -Name 'TemplateId')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($staleTemplateId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Template-ID' -Value $staleTemplateId
                }

                & $writeTemplateClassification $staleAssessment
            }
        }

        if ($buckets.Missing.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'FEHLENDE BEZIEHUNGEN'

            foreach ($missingAssessment in $buckets.Missing) {
                $missingVersionText = & $formatVersion (
                    Get-SafeProperty -InputObject $missingAssessment -Name 'DesiredTemplateVersion'
                )

                if ([string]::IsNullOrWhiteSpace($missingVersionText)) {
                    $missingVersionText = 'Version unbekannt'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $missingAssessment) $missingVersionText 'Missing'
                )
                $missingTemplateId = ([string] (Get-SafeProperty -InputObject $missingAssessment -Name 'TemplateId')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($missingTemplateId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Template-ID' -Value $missingTemplateId
                }

                & $writeTemplateClassification $missingAssessment
            }
        }

        if ($buckets.Pending.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AUSSTEHENDE REQUESTS'

            foreach ($pendingAssessment in $buckets.Pending) {
                $pendingVersionText = & $formatVersion (
                    Get-SafeProperty -InputObject $pendingAssessment -Name 'DesiredTemplateVersion'
                )

                if ([string]::IsNullOrWhiteSpace($pendingVersionText)) {
                    $pendingVersionText = 'Version unbekannt'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $pendingAssessment) $pendingVersionText ''
                )
                $pendingRequestIds = & $joinValues @(
                    Get-SafeArray -InputObject $pendingAssessment -Name 'PendingRequestIds'
                )

                if (-not [string]::IsNullOrWhiteSpace($pendingRequestIds)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $pendingRequestIds
                }

                $pendingStateText = if (
                    [string] (Get-SafeProperty -InputObject $pendingAssessment -Name 'RequestState') -eq 'DuplicatePending'
                ) {
                    'DuplicatePending'
                }
                else {
                    'Pending'
                }

                Write-GovernanceDetailField -Indent 1 -Label 'Status' -Value $pendingStateText
            }
        }

        if ($buckets.Orphan.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'VERWAISTE BEZIEHUNGEN'

            foreach ($orphanAssessment in $buckets.Orphan) {
                & $writeFinding $orphanAssessment 'Orphan' '' -ShowTemplateId -ShowRelationshipIds
            }
        }

        if ($buckets.Empty.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'LEERE BEZIEHUNGEN'

            foreach ($emptyAssessment in $buckets.Empty) {
                & $writeFinding $emptyAssessment 'Empty' '' -ShowTemplateId -ShowRelationshipIds
            }
        }

        if ($buckets.OtherGroup.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'ANDERE TENANT-GRUPPE'

            foreach ($otherGroupAssessment in $buckets.OtherGroup) {
                & $writeFinding $otherGroupAssessment 'OtherGroup' '' -ShowTemplateId -ShowRelationshipIds
            }
        }

        if ($buckets.Duplicate.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'DOPPELTE BEZIEHUNGEN'

            foreach ($duplicateAssessment in $buckets.Duplicate) {
                & $writeFinding $duplicateAssessment 'Doppelte aktive Beziehungen' '' -ShowTemplateId -ShowRelationshipIds
            }
        }

        if ($buckets.UnknownRequest.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'UNKLARER REQUESTSTATUS'

            foreach ($unknownAssessment in $buckets.UnknownRequest) {
                & $writeFinding $unknownAssessment 'Unknown' '' -ShowTemplateId
            }
        }

        if ($buckets.DataUnavailable.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'DATEN NICHT VERFÜGBAR'

            foreach ($unavailableAssessment in $buckets.DataUnavailable) {
                & $writeFinding $unavailableAssessment 'DataUnavailable' '' -ShowTemplateId -ShowRelationshipIds
            }
        }

        if ($buckets.Advisory.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'WEITERE HINWEISE'

            foreach ($advisoryAssessment in $buckets.Advisory) {
                $advisoryState = [string] (
                    Get-SafeProperty -InputObject $advisoryAssessment -Name 'RelationshipState'
                )
                & $writeFinding $advisoryAssessment $advisoryState '' -ShowTemplateId
            }
        }

        # Ausstehende Requests eines Members ohne Bewertungen (Onboarding) bleiben als Memberbefund sichtbar.
        if ($assessments.Count -eq 0) {
            $memberPendingRequestIds = & $joinValues @(
                Get-SafeArray -InputObject $member -Name 'PendingRequestIds'
            )

            if (-not [string]::IsNullOrWhiteSpace($memberPendingRequestIds)) {
                Write-GovernanceDetailHeading -Title 'AUSSTEHENDE REQUESTS'
                Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $memberPendingRequestIds
                Write-GovernanceDetailField -Indent 1 -Label 'Status' -Value 'Pending'
            }
        }

        # Die Request-Historie erscheint nur als statusbewusster Zähler je Template. Vollständige Request-ID-Listen
        # bleiben in den strukturierten Ergebnissen und in der Logdatei erhalten und werden hier nicht wiederholt.
        $historyRows = [System.Collections.Generic.List[object]]::new()
        $unclassifiedRows = [System.Collections.Generic.List[object]]::new()
        $ambiguousCorrelation = $false

        foreach ($assessment in $assessments) {
            $requestObjects = @(Get-SafeArray -InputObject $assessment -Name 'Requests')
            $requestIds = @(Get-SafeArray -InputObject $assessment -Name 'RequestIds')

            if ($requestObjects.Count -eq 0) {
                # Ohne Request-Objekte ist keine statusbewusste Zuordnung möglich; der Zähler wird nicht erfunden.
                if ($requestIds.Count -gt 0) {
                    $unclassifiedRows.Add($assessment)
                }

                continue
            }

            $acceptedCount = @(
                $requestObjects |
                    Where-Object { (& $getRequestStatus $_) -eq 'accepted' }
            ).Count

            if ($acceptedCount -gt 0) {
                $historyRows.Add([pscustomobject]@{
                        Assessment    = $assessment
                        AcceptedCount = $acceptedCount
                    })
            }

            if (
                [string] (Get-SafeProperty -InputObject $assessment -Name 'LifecycleCorrelation') -eq 'CorrelationAmbiguous'
            ) {
                $ambiguousCorrelation = $true
            }
        }

        if ($historyRows.Count -gt 0 -or $unclassifiedRows.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'REQUEST-HISTORIE'

            foreach ($historyRow in $historyRows) {
                Write-Log -Wrap -Message (
                    "$(Format-GovernanceMaintenanceItemLabel -Item $historyRow.Assessment) | " +
                    "Historisch angenommene Requests: $($historyRow.AcceptedCount)"
                )
            }

            foreach ($unclassifiedRow in $unclassifiedRows) {
                Write-Log -Wrap -Message (
                    "$(Format-GovernanceMaintenanceItemLabel -Item $unclassifiedRow) | " +
                    'Request-Historie nicht eindeutig klassifizierbar'
                )
            }

            # Eine mehrdeutige historische Zuordnung ist kein aktueller Fehler und erscheint deshalb genau einmal als
            # informativer Hinweis, nicht je betroffenem Template.
            if ($ambiguousCorrelation) {
                Write-Log -Wrap -WrapIndent 9 -Message 'Hinweis: Historische Request-Zuordnungen sind nicht vollständig eindeutig.'
                Write-Log -Wrap -WrapIndent 9 -Message 'Dies beeinflusst die Bewertung aktueller Pending Requests nicht.'
            }
        }

        foreach ($memberDiagnostic in @(Get-SafeArray -InputObject $member -Name 'Diagnostics')) {
            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $memberDiagnostic)
        }
    }

    # Nicht konfigurierte Tenants erscheinen als eigener Abschnitt nach den Memberabschnitten. Der Befund wird genau
    # einmal aus dem autoritativen Ergebnis gelesen; die Sammlung wird weder je Member erneut gezählt noch aus
    # Einzelbewertungen rekonstruiert. Es entstehen keine zusätzlichen Graph-Aufrufe.
    $untrackedDetails = Get-GovernanceUntrackedTenantPresentation -Result $items

    if ($untrackedDetails.Available -and $untrackedDetails.ClassificationState -eq 'Verified') {
        Write-GovernanceDetailHeading -Title 'NICHT KONFIGURIERTE TENANTS'
        Write-GovernanceCounterLine -Item @(
            "Tenants: $($untrackedDetails.UntrackedTenantCount)"
            "Aktive Beziehungen: $($untrackedDetails.UntrackedRelationshipCount)"
        )

        foreach ($tenant in @($untrackedDetails.UntrackedTenants)) {
            if ($null -eq $tenant) {
                continue
            }

            $tenantRelationships = @(Get-SafeArray -InputObject $tenant -Name 'Relationships')
            $tenantState = [string] (Get-SafeProperty -InputObject $tenant -Name 'ConfigurationState')

            Write-Log -Message ''
            Write-Log -Wrap -Message (Format-GovernanceUntrackedTenantIdentity -Tenant $tenant)
            Write-GovernanceDetailField -Indent 1 -Label 'Tenant-ID' -Value ([string] (Get-SafeProperty -InputObject $tenant -Name 'TenantId'))
            Write-GovernanceDetailField -Indent 1 -Label 'Tenant-Name' -Value ([string] (Get-SafeProperty -InputObject $tenant -Name 'TenantName'))
            Write-GovernanceDetailField -Indent 1 -Label 'Konfiguration' -Value $(if ([string]::IsNullOrWhiteSpace($tenantState)) { 'UntrackedTenant' } else { $tenantState })
            Write-GovernanceDetailField -Indent 1 -Label 'Aktive Beziehungen' -Value ([int] (Get-SafeProperty -InputObject $tenant -Name 'ActiveRelationshipCount' -Default $tenantRelationships.Count))

            foreach ($tenantRelationship in $tenantRelationships) {
                if ($null -eq $tenantRelationship) {
                    continue
                }

                Write-Log -Message ''
                Write-Log -Wrap -Message (
                    (Format-GovernanceUntrackedRelationshipLine -Relationship $tenantRelationship -TemplateInventoryComplete $untrackedDetails.TemplateInventoryComplete).Line
                )
                Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value ([string] (Get-SafeProperty -InputObject $tenantRelationship -Name 'RelationshipId'))
                Write-GovernanceDetailField -Indent 1 -Label 'Template-ID' -Value ([string] (Get-SafeProperty -InputObject $tenantRelationship -Name 'PolicyTemplateId'))

                # Fehlende Angaben erscheinen als (keine), damit kein leerer Wert wie eine erfundene Angabe wirkt.
                $detailTemplateName = ([string] (
                    Get-SafeProperty -InputObject $tenantRelationship -Name 'PolicyTemplateDisplayName'
                )).Trim()
                $detailTemplateState = ([string] (
                    Get-SafeProperty -InputObject $tenantRelationship -Name 'TemplateManagementState'
                )).Trim()
                Write-GovernanceDetailField -Indent 1 -Label 'Template-Name' -Value $(if ([string]::IsNullOrWhiteSpace($detailTemplateName)) { '(keine)' } else { $detailTemplateName })
                Write-GovernanceDetailField -Indent 1 -Label 'Template-Version' -Value ([string] (Get-SafeProperty -InputObject $tenantRelationship -Name 'PolicyTemplateVersion'))
                Write-GovernanceDetailField -Indent 1 -Label 'Template-Klassifikation' -Value $(if ([string]::IsNullOrWhiteSpace($detailTemplateState)) { '(keine)' } else { $detailTemplateState })
                Write-GovernanceDetailField -Indent 1 -Label 'Template im Inventar' -Value $(if ([bool] (Get-SafeProperty -InputObject $tenantRelationship -Name 'TemplateExists' -Default $false)) { 'Ja' } else { 'Nein' })
                Write-GovernanceDetailField -Indent 1 -Label 'Status' -Value ([string] (Get-SafeProperty -InputObject $tenantRelationship -Name 'Status'))
                Write-GovernanceDetailField -Indent 1 -Label 'CreatedType' -Value ([string] (Get-SafeProperty -InputObject $tenantRelationship -Name 'CreatedType'))
                Write-GovernanceDetailField -Indent 1 -Label 'Systembeziehung' -Value $(if ([bool] (Get-SafeProperty -InputObject $tenantRelationship -Name 'IsSystemRelationship' -Default $false)) { 'Ja' } else { 'Nein' })

                # Ein fehlendes Template ist nur belastbar, solange das Inventar vollständig gelesen wurde.
                if (-not [bool] (Get-SafeProperty -InputObject $tenantRelationship -Name 'TemplateExists' -Default $false)) {
                    $missingReason = if ($untrackedDetails.TemplateInventoryComplete) {
                        'Template nicht im vollständigen Master-Template-Inventar.'
                    }
                    else {
                        'Template-Inventar unvollständig; ein fehlendes Template ist nicht belastbar.'
                    }
                    Write-GovernanceDetailField -Indent 1 -Label 'Hinweis' -Value $missingReason
                }
            }
        }

        foreach ($tenantDiagnostic in @($untrackedDetails.Diagnostics)) {
            if ([string]::IsNullOrWhiteSpace([string] $tenantDiagnostic)) {
                continue
            }

            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $tenantDiagnostic)
        }
    }
    elseif ($untrackedDetails.Available -and $untrackedDetails.ClassificationState -eq 'Suppressed') {
        Write-GovernanceDetailHeading -Title 'NICHT KONFIGURIERTE TENANTS'
        Write-Log -Wrap -Message 'Die Prüfung auf nicht konfigurierte Tenants konnte nicht vollständig durchgeführt werden.'

        $detailReason = ([string] $untrackedDetails.Reason).Trim()

        if (-not [string]::IsNullOrWhiteSpace($detailReason)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Grund' -Value $detailReason
        }

        foreach ($tenantDiagnostic in @($untrackedDetails.Diagnostics)) {
            if ([string]::IsNullOrWhiteSpace([string] $tenantDiagnostic)) {
                continue
            }

            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $tenantDiagnostic)
        }
    }
}

function Write-GovernanceMaintenanceUpdateDetails {
    <#
    .SYNOPSIS
    Rendert die zustandsbewussten Ausgabedetails der sichtbaren Option [5] aus den bereits ausgeführten Ergebnissen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion liest ausschließlich die strukturierten Member- und Item-Ergebnisse aus
    Invoke-GovernanceMaintenanceUpdate. Sie ordnet jedes Item genau einer Zustandsgruppe zu und zeigt je Member nur die
    tatsächlich belegten Gruppen: aktuelle Beziehungen, verifizierte Aktualisierungen, neu erstellte Beziehungen,
    ausstehende Requests, blockierte, übersprungene, fehlgeschlagene und nicht verifizierte Elemente, ausgeschlossene
    OtherGroup-Elemente sowie sonstige Hinweise. Aktuelle Beziehungen zeigen ihren bestehenden Zustand ohne
    Ausführungs-, Annahme- oder Verifikationsfelder. Ausgeführte Änderungen zeigen Request-ID, Beziehungs-ID und
    TransitionType. Die Request-Historie erscheint als Zähler je Template; einzelne historische Request-IDs werden hier
    bewusst nicht wiederholt. Die Funktion klassifiziert nicht neu, verändert keine Ergebnisobjekte, authentifiziert
    keinen Member und ruft Microsoft Graph nicht auf.

    .PARAMETER Result
    Finale Update-Ergebnisse des abgeschlossenen Vorgangs.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Gruppenzuordnung folgt ausschließlich den strukturierten Feldern State, TransitionType, AcceptanceStatus und
    VerificationStatus. Template-Namen und Anzeigepositionen entscheiden nie über die Gruppe. Leere Gruppen und
    Nullzähler erscheinen nicht; die vollständigen Zähler bleiben in den strukturierten Ergebnissen erhalten.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $items = @($Result | Where-Object { $null -ne $_ })

    if ($items.Count -eq 0) {
        Write-Log -Wrap -Message 'Keine Aktualisierungsergebnisse vorhanden.'
        return
    }

    # Der Versionspfeil folgt der vorhandenen Konsolenkonvention aus Write-GovernanceMaintenanceUpdatePlan.
    $versionArrow = if ((Get-ConsoleStyle).Unicode) { [string] [char] 0x2192 } else { '->' }

    # Reine Lesehilfen: Sie formatieren ausschließlich bereits vorhandene Ergebnisfelder und leiten nichts ab.
    $formatVersion = {
        param(
            [AllowNull()]
            [object] $Value
        )

        if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
            return ''
        }

        return "v$([string] $Value)"
    }
    $firstValue = {
        param(
            [AllowNull()]
            [AllowEmptyCollection()]
            [object[]] $Value
        )

        foreach ($entry in @($Value)) {
            if (-not [string]::IsNullOrWhiteSpace([string] $entry)) {
                return [string] $entry
            }
        }

        return ''
    }
    $formatTransition = {
        param(
            [AllowNull()]
            [object] $FromValue,

            [AllowNull()]
            [object] $ToValue
        )

        $fromText = & $formatVersion $FromValue
        $toText = & $formatVersion $ToValue

        if ([string]::IsNullOrWhiteSpace($fromText)) {
            return $toText
        }

        if ([string]::IsNullOrWhiteSpace($toText) -or $fromText -eq $toText) {
            return $fromText
        }

        return "$fromText $versionArrow $toText"
    }
    $formatItemLine = {
        param(
            [string] $Label,

            [AllowEmptyString()]
            [string] $VersionText,

            [AllowEmptyString()]
            [string] $StatusText
        )

        $lineParts = [System.Collections.Generic.List[string]]::new()
        $lineParts.Add($Label)

        if (-not [string]::IsNullOrWhiteSpace($VersionText)) {
            $lineParts.Add($VersionText)
        }

        if (-not [string]::IsNullOrWhiteSpace($StatusText)) {
            $lineParts.Add($StatusText)
        }

        return ($lineParts.ToArray() -join ' | ')
    }

    # Gemeinsame Darstellung aller nicht erfolgreichen Elemente. Sie zeigt ausschließlich vorhandene Felder und
    # wiederholt weder die Member-Identität noch den Template-Namen.
    $writeProblemItem = {
        param(
            [Parameter(Mandatory)]
            [object] $Item,

            [Parameter(Mandatory)]
            [string] $StatusText,

            [AllowEmptyString()]
            [string] $VersionText = '',

            [AllowNull()]
            [object] $Presentation = $null,

            # Der strukturierte Beziehungszustand wird nur dort ergänzt, wo er die Ursache unterscheidet.
            [switch] $ShowState
        )

        # Die Präsentation wird, wenn der Aufrufer sie bereits ermittelt hat, unverändert weiterverwendet.
        if ($null -eq $Presentation) {
            $Presentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $Item
        }

        Write-Log -Wrap -Message (
            & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $Item) $VersionText $StatusText
        )
        $templateId = ([string] (Get-SafeProperty -InputObject $Item -Name 'TemplateId')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($templateId)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Template-ID' -Value $templateId
        }

        $requestId = ([string] (Get-SafeProperty -InputObject $Item -Name 'RequestId')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($requestId)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $requestId
        }

        if ($ShowState -and -not [string]::IsNullOrWhiteSpace([string] $Presentation.StateText)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Zustand' -Value ([string] $Presentation.StateText)
        }

        $reason = ([string] (Get-SafeProperty -InputObject $Item -Name 'Reason')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($reason)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Grund' -Value $reason
        }

        $errorText = ([string] (Get-SafeProperty -InputObject $Item -Name 'Error')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($errorText)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Fehler' -Value (Protect-SensitiveText -Value $errorText)
        }

        foreach ($diagnosticText in @(Get-SafeArray -InputObject $Item -Name 'Diagnostics')) {
            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $diagnosticText)
        }

        if (-not [string]::IsNullOrWhiteSpace([string] $Presentation.Recommendation)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Nächster Schritt' -Value ([string] $Presentation.Recommendation)
        }
    }

    for ($memberIndex = 0; $memberIndex -lt $items.Count; $memberIndex++) {
        $member = $items[$memberIndex]
        $memberItems = @(Get-SafeArray -InputObject $member -Name 'Items')
        $memberStatus = [string] (Get-SafeProperty -InputObject $member -Name 'Status')
        $memberError = ([string] (Get-SafeProperty -InputObject $member -Name 'Error')).Trim()

        # Beziehungen zählt ausschließlich Items mit Template-Bezug; reine Konfigurations- oder Bewertungsitems
        # erscheinen in ihrer eigenen Gruppe und verfälschen die Beziehungszahl nicht.
        $relationshipCount = @(
            $memberItems |
                Where-Object {
                    -not [string]::IsNullOrWhiteSpace(
                        [string] (Get-SafeProperty -InputObject $_ -Name 'TemplateId')
                    )
                }
        ).Count

        Write-Log -Message ''
        Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $member)
        Write-Log -Wrap -Message "Status: $memberStatus | Beziehungen: $relationshipCount"

        if (-not [string]::IsNullOrWhiteSpace($memberError)) {
            Write-GovernanceDetailField -Indent 1 -Label 'Fehler' -Value (Protect-SensitiveText -Value $memberError)
        }

        # Jedes Item gehört genau einer Gruppe. Die Reihenfolge der Prüfungen bildet die Rangfolge der Zustände ab;
        # ein Item wird nie über seinen Template-Namen oder seine Anzeigeposition zugeordnet.
        $buckets = [ordered]@{
            Current    = [System.Collections.Generic.List[object]]::new()
            Updated    = [System.Collections.Generic.List[object]]::new()
            Created    = [System.Collections.Generic.List[object]]::new()
            Pending    = [System.Collections.Generic.List[object]]::new()
            Blocked    = [System.Collections.Generic.List[object]]::new()
            Skipped    = [System.Collections.Generic.List[object]]::new()
            Failed     = [System.Collections.Generic.List[object]]::new()
            Unverified = [System.Collections.Generic.List[object]]::new()
            Excluded   = [System.Collections.Generic.List[object]]::new()
            Advisory   = [System.Collections.Generic.List[object]]::new()
        }

        foreach ($memberItem in $memberItems) {
            $itemState = [string] (Get-SafeProperty -InputObject $memberItem -Name 'State')
            $transitionType = [string] (Get-SafeProperty -InputObject $memberItem -Name 'TransitionType' -Default '')
            $acceptanceStatus = [string] (Get-SafeProperty -InputObject $memberItem -Name 'AcceptanceStatus')
            $verificationStatus = [string] (Get-SafeProperty -InputObject $memberItem -Name 'VerificationStatus')

            if ($itemState -eq 'Current') {
                $buckets.Current.Add($memberItem)
            }
            elseif ($itemState -eq 'Accepted_Verified') {
                if ($transitionType -eq 'CreatedNewRelationship') {
                    $buckets.Created.Add($memberItem)
                }
                elseif ($transitionType -in @('InPlaceUpdated', 'ReplacedRelationship', 'Unchanged')) {
                    $buckets.Updated.Add($memberItem)
                }
                else {
                    # Ohne eindeutige Übergangsevidenz gilt eine Änderung nie als verifiziert.
                    $buckets.Unverified.Add($memberItem)
                }
            }
            elseif ($itemState -eq 'Accepted_Unverified') {
                $buckets.Unverified.Add($memberItem)
            }
            elseif ($itemState -in $script:MaintenanceFailedStates) {
                $buckets.Failed.Add($memberItem)
            }
            elseif ($acceptanceStatus -eq 'Accepted' -and $verificationStatus -eq 'Failed') {
                # Eine angenommene, aber nicht verifizierbare Änderung ist kein Planblocker, sondern eine offene
                # Verifikation; dazu zählen auch mehrere aktive Endbeziehungen nach der Annahme.
                $buckets.Unverified.Add($memberItem)
            }
            elseif ($itemState -in $script:MaintenanceBlockedStates) {
                $buckets.Blocked.Add($memberItem)
            }
            elseif ($itemState -eq 'AcceptanceSkipped') {
                $buckets.Skipped.Add($memberItem)
            }
            elseif ($itemState -in @('Missing_PendingRequest', 'Stale_PendingRequest', 'RequestCreated')) {
                $buckets.Pending.Add($memberItem)
            }
            elseif ($itemState -in $script:MaintenanceExcludedStates) {
                $buckets.Excluded.Add($memberItem)
            }
            else {
                # Unbekannte Zustände bleiben sichtbar, statt stillschweigend zu verschwinden.
                $buckets.Advisory.Add($memberItem)
            }
        }

        if ($buckets.Current.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AKTUELLE BEZIEHUNGEN'

            foreach ($currentItem in $buckets.Current) {
                $currentVersionText = & $formatVersion (Get-SafeProperty -InputObject $currentItem -Name 'DesiredVersion')

                if ([string]::IsNullOrWhiteSpace($currentVersionText)) {
                    $currentVersionText = 'Version unbekannt'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $currentItem) $currentVersionText 'Current'
                )
                $currentRelationshipId = & $firstValue @(
                    Get-SafeArray -InputObject $currentItem -Name 'InitialRelationshipIds'
                )

                if (-not [string]::IsNullOrWhiteSpace($currentRelationshipId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value $currentRelationshipId
                }
            }
        }

        if ($buckets.Updated.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AKTUALISIERTE BEZIEHUNGEN'

            foreach ($updatedItem in $buckets.Updated) {
                $updatedTransitionType = [string] (Get-SafeProperty -InputObject $updatedItem -Name 'TransitionType')
                $updatedInitialVersions = @(
                    Get-SafeArray -InputObject $updatedItem -Name 'InitialRelationshipVersions'
                )
                $updatedInitialVersion = if ($updatedInitialVersions.Count -gt 0) {
                    $updatedInitialVersions[0]
                }
                else {
                    $null
                }
                $updatedVersionText = & $formatTransition $updatedInitialVersion (
                    Get-SafeProperty -InputObject $updatedItem -Name 'DesiredVersion'
                )

                if ([string]::IsNullOrWhiteSpace($updatedVersionText)) {
                    $updatedVersionText = 'Version unbekannt'
                }

                $updatedStatusText = if (
                    [string] (Get-SafeProperty -InputObject $updatedItem -Name 'VerificationStatus') -eq 'Verified'
                ) {
                    'Verifiziert'
                }
                else {
                    'Nicht verifiziert'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $updatedItem) $updatedVersionText $updatedStatusText
                )
                $updatedRequestId = ([string] (Get-SafeProperty -InputObject $updatedItem -Name 'RequestId')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($updatedRequestId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $updatedRequestId
                }

                $updatedInitialId = & $firstValue @(
                    Get-SafeArray -InputObject $updatedItem -Name 'InitialRelationshipIds'
                )
                $updatedFinalId = & $firstValue @(
                    Get-SafeArray -InputObject $updatedItem -Name 'FinalRelationshipIds'
                )

                if ($updatedTransitionType -eq 'ReplacedRelationship') {
                    if (-not [string]::IsNullOrWhiteSpace($updatedInitialId)) {
                        Write-GovernanceDetailField -Indent 1 -Label 'Alte Beziehung' -Value $updatedInitialId
                    }

                    if (-not [string]::IsNullOrWhiteSpace($updatedFinalId)) {
                        Write-GovernanceDetailField -Indent 1 -Label 'Neue Beziehung' -Value $updatedFinalId
                    }
                }
                elseif (-not [string]::IsNullOrWhiteSpace($updatedFinalId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value $updatedFinalId
                }

                if (-not [string]::IsNullOrWhiteSpace($updatedTransitionType)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Übergang' -Value $updatedTransitionType
                }
            }
        }

        if ($buckets.Created.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'NEU ERSTELLTE BEZIEHUNGEN'

            foreach ($createdItem in $buckets.Created) {
                $createdVersionText = & $formatVersion (Get-SafeProperty -InputObject $createdItem -Name 'DesiredVersion')

                if ([string]::IsNullOrWhiteSpace($createdVersionText)) {
                    $createdVersionText = 'Version unbekannt'
                }

                $createdStatusText = if (
                    [string] (Get-SafeProperty -InputObject $createdItem -Name 'VerificationStatus') -eq 'Verified'
                ) {
                    'Verifiziert'
                }
                else {
                    'Nicht verifiziert'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $createdItem) $createdVersionText $createdStatusText
                )
                $createdRequestId = ([string] (Get-SafeProperty -InputObject $createdItem -Name 'RequestId')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($createdRequestId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $createdRequestId
                }

                $createdFinalId = & $firstValue @(
                    Get-SafeArray -InputObject $createdItem -Name 'FinalRelationshipIds'
                )

                if (-not [string]::IsNullOrWhiteSpace($createdFinalId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Beziehung-ID' -Value $createdFinalId
                }

                $createdTransitionType = [string] (Get-SafeProperty -InputObject $createdItem -Name 'TransitionType')

                if (-not [string]::IsNullOrWhiteSpace($createdTransitionType)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Übergang' -Value $createdTransitionType
                }
            }
        }

        if ($buckets.Pending.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AUSSTEHENDE REQUESTS'

            foreach ($pendingItem in $buckets.Pending) {
                $pendingVersionText = & $formatVersion (Get-SafeProperty -InputObject $pendingItem -Name 'DesiredVersion')

                if ([string]::IsNullOrWhiteSpace($pendingVersionText)) {
                    $pendingVersionText = 'Version unbekannt'
                }

                Write-Log -Wrap -Message (
                    & $formatItemLine (Format-GovernanceMaintenanceItemLabel -Item $pendingItem) $pendingVersionText ''
                )
                $pendingRequestId = ([string] (Get-SafeProperty -InputObject $pendingItem -Name 'RequestId')).Trim()

                if (-not [string]::IsNullOrWhiteSpace($pendingRequestId)) {
                    Write-GovernanceDetailField -Indent 1 -Label 'Request-ID' -Value $pendingRequestId
                }

                Write-GovernanceDetailField -Indent 1 -Label 'Status' -Value 'Genehmigung ausstehend'
            }
        }

        if ($buckets.Blocked.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'BLOCKIERTE ELEMENTE'

            foreach ($blockedItem in $buckets.Blocked) {
                & $writeProblemItem $blockedItem 'Blockiert' '' $null -ShowState
            }
        }

        if ($buckets.Skipped.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'ÜBERSPRUNGENE ELEMENTE'

            foreach ($skippedItem in $buckets.Skipped) {
                & $writeProblemItem $skippedItem 'Übersprungen'
            }
        }

        if ($buckets.Failed.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'FEHLGESCHLAGENE ELEMENTE'

            foreach ($failedItem in $buckets.Failed) {
                & $writeProblemItem $failedItem 'Fehlgeschlagen'
            }
        }

        if ($buckets.Unverified.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'NICHT VERIFIZIERTE ÄNDERUNGEN'

            foreach ($unverifiedItem in $buckets.Unverified) {
                $unverifiedInitialVersions = @(
                    Get-SafeArray -InputObject $unverifiedItem -Name 'InitialRelationshipVersions'
                )
                $unverifiedInitialVersion = if ($unverifiedInitialVersions.Count -gt 0) {
                    $unverifiedInitialVersions[0]
                }
                else {
                    $null
                }
                $unverifiedVersionText = & $formatTransition $unverifiedInitialVersion (
                    Get-SafeProperty -InputObject $unverifiedItem -Name 'DesiredVersion'
                )

                if ([string]::IsNullOrWhiteSpace($unverifiedVersionText)) {
                    $unverifiedVersionText = 'Version unbekannt'
                }

                & $writeProblemItem $unverifiedItem 'Nicht verifiziert' $unverifiedVersionText
            }
        }

        if ($buckets.Excluded.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'AUSGESCHLOSSENE ELEMENTE'

            foreach ($excludedItem in $buckets.Excluded) {
                & $writeProblemItem $excludedItem 'Ausgeschlossen'
                Write-GovernanceDetailField -Indent 1 -Label 'Hinweis' -Value 'Ausgeschlossen, kein Fehler.'
            }
        }

        if ($buckets.Advisory.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'WEITERE HINWEISE'

            foreach ($advisoryItem in $buckets.Advisory) {
                $advisoryPresentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $advisoryItem
                & $writeProblemItem $advisoryItem ([string] $advisoryPresentation.Category) '' $advisoryPresentation
            }
        }

        # Die Request-Historie erscheint nur als Zähler je Template. Einzelne historische Request-IDs bleiben in den
        # strukturierten Ergebnissen und in der Logdatei erhalten und werden hier bewusst nicht wiederholt.
        $historyItems = @(
            $memberItems |
                Where-Object {
                    [int] (Get-SafeProperty -InputObject $_ -Name 'AcceptedRequestCount' -Default 0) -gt 0
                }
        )

        if ($historyItems.Count -gt 0) {
            Write-GovernanceDetailHeading -Title 'REQUEST-HISTORIE'

            foreach ($historyItem in $historyItems) {
                Write-Log -Wrap -Message (
                    "$(Format-GovernanceMaintenanceItemLabel -Item $historyItem) | " +
                    "Historisch angenommene Requests: $([int] (Get-SafeProperty -InputObject $historyItem -Name 'AcceptedRequestCount' -Default 0))"
                )
            }

            # Eine mehrdeutige historische Zuordnung ist kein aktueller Fehler und erscheint deshalb genau einmal als
            # informativer Hinweis, nicht je betroffenem Template.
            $ambiguousCorrelation = @(
                $memberItems |
                    Where-Object {
                        [string] (Get-SafeProperty -InputObject $_ -Name 'LifecycleCorrelation') -eq 'CorrelationAmbiguous'
                    }
            ).Count -gt 0

            if ($ambiguousCorrelation) {
                Write-Log -Wrap -WrapIndent 9 -Message 'Hinweis: Historische Request-Zuordnungen sind nicht vollständig eindeutig.'
                Write-Log -Wrap -WrapIndent 9 -Message 'Dies beeinflusst die Bewertung aktueller Pending Requests nicht.'
            }
        }

        foreach ($memberDiagnostic in @(Get-SafeArray -InputObject $member -Name 'Diagnostics')) {
            Write-GovernanceDetailField -Indent 1 -Label 'Diagnose' -Value ([string] $memberDiagnostic)
        }

        # Der Hinweis erscheint nur, wenn ausschließlich aktuelle Beziehungen vorliegen und keinerlei ausstehende,
        # blockierte, fehlgeschlagene, unverifizierte, übersprungene, ausgeschlossene oder beratende Arbeit existiert.
        $noAction = (
            $memberItems.Count -gt 0 -and
            $buckets.Current.Count -eq $memberItems.Count -and
            $buckets.Updated.Count -eq 0 -and
            $buckets.Created.Count -eq 0 -and
            $buckets.Pending.Count -eq 0 -and
            $buckets.Blocked.Count -eq 0 -and
            $buckets.Skipped.Count -eq 0 -and
            $buckets.Failed.Count -eq 0 -and
            $buckets.Unverified.Count -eq 0 -and
            $buckets.Excluded.Count -eq 0 -and
            $buckets.Advisory.Count -eq 0 -and
            [string]::IsNullOrWhiteSpace($memberError)
        )

        if ($noAction) {
            Write-Log -Message ''
            Write-Log -Wrap -Message 'Keine Änderungen ausgeführt.'
        }
    }
}

function Write-GovernanceRelationshipCleanupDetails {
    <#
    .SYNOPSIS
    Rendert die Ausgabedetails der sichtbaren Option [6] aus den bereits ausgeführten Bereinigungsergebnissen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion liest ausschließlich die strukturierten Member- und Kandidatenergebnisse aus
    Invoke-GovernanceRelationshipCleanup. Je Member erscheinen Status und Zähler; je Kandidat Kandidatentyp,
    Beziehungs-ID, Template-ID und -Version, Ausgangsstatus, Bestätigungsentscheidung, Revalidierung,
    Beendigungsanforderung, Endverifikation, Ergebnis und Grund sowie die Korrelations-IDs. Eine unverifizierte
    Beendigung wird nie als verifizierte Beendigung dargestellt. Die Funktion löst keine Beendigung und keine
    Bestätigung aus, ruft Microsoft Graph nicht auf und verändert keine Ergebnisobjekte.

    .PARAMETER Result
    Member-Ergebnisse des abgeschlossenen Bereinigungsvorgangs.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Nur der Endzustand TerminatedVerified gilt als verifizierte Beendigung.
    #>
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Result = @()
    )

    $members = @($Result | Where-Object { $null -ne $_ })

    if ($members.Count -eq 0) {
        Write-Log -Wrap -Message 'Keine Bereinigungsergebnisse vorhanden.'
        return
    }

    for ($index = 0; $index -lt $members.Count; $index++) {
        $member = $members[$index]
        $status = [string] (Get-SafeProperty -InputObject $member -Name 'Status')
        Write-GovernanceDetailHeading -Title "[$($index + 1)] $(Format-GovernanceMemberIdentity -Identity $member) | $status"
        Write-GovernanceCounterLine -Indent 1 -Item @(
            "Kandidaten gefunden: $([int] (Get-SafeProperty -InputObject $member -Name 'CandidatesFound' -Default 0))"
            "Beendet: $([int] (Get-SafeProperty -InputObject $member -Name 'CandidatesTerminated' -Default 0))"
            "Verifiziert: $([int] (Get-SafeProperty -InputObject $member -Name 'CandidatesVerified' -Default 0))"
            "Unverifiziert: $([int] (Get-SafeProperty -InputObject $member -Name 'CandidatesAcceptedUnverified' -Default 0))"
        )
        Write-GovernanceCounterLine -Indent 1 -Item @(
            "Ergebnis unklar: $([int] (Get-SafeProperty -InputObject $member -Name 'CandidatesOutcomeUnknown' -Default 0))"
            "Blockiert: $([int] (Get-SafeProperty -InputObject $member -Name 'BlockedItems' -Default 0))"
            "Ausgeschlossen: $([int] (Get-SafeProperty -InputObject $member -Name 'ExcludedItems' -Default 0))"
        )

        $memberError = ([string] (Get-SafeProperty -InputObject $member -Name 'Error')).Trim()

        if (-not [string]::IsNullOrWhiteSpace($memberError)) {
            Write-GovernanceDetailField -Label 'Fehler' -Value (Protect-SensitiveText -Value $memberError)
        }

        $memberItems = @(Get-SafeArray -InputObject $member -Name 'Items')

        for ($itemIndex = 0; $itemIndex -lt $memberItems.Count; $itemIndex++) {
            $item = $memberItems[$itemIndex]
            $category = [string] (Get-SafeProperty -InputObject $item -Name 'Category')
            $candidateType = [string] (Get-SafeProperty -InputObject $item -Name 'CandidateType')
            $outcome = [string] (Get-SafeProperty -InputObject $item -Name 'Outcome')
            $outcomeReason = ([string] (Get-SafeProperty -InputObject $item -Name 'OutcomeReason')).Trim()
            $eligibilityReason = ([string] (Get-SafeProperty -InputObject $item -Name 'EligibilityReason')).Trim()
            $versionValue = Get-SafeProperty -InputObject $item -Name 'PolicyTemplateVersion'
            $versionText = if ($null -eq $versionValue) { 'Version unbekannt' } else { "v$versionValue" }
            $typeText = if ([string]::IsNullOrWhiteSpace($candidateType)) { [string] (Get-SafeProperty -InputObject $item -Name 'RelationshipState') } else { $candidateType }

            Write-Log -Indent 1 -Wrap -WrapIndent 4 -Message (
                "[$($index + 1).$($itemIndex + 1)] $typeText | $versionText | $category | $outcome"
            )
            Write-GovernanceDetailField -Indent 2 -Label 'Beziehung-ID' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'RelationshipId'))
            Write-GovernanceDetailField -Indent 2 -Label 'Template-ID' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'PolicyTemplateId'))
            Write-GovernanceDetailField -Indent 2 -Label 'Ausgangsstatus' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'InitialRelationshipStatus'))
            Write-GovernanceDetailField -Indent 2 -Label 'Bestätigung' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'ConfirmationDecision'))
            Write-GovernanceDetailField -Indent 2 -Label 'Revalidierung' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'RevalidationStatus'))
            Write-GovernanceDetailField -Indent 2 -Label 'Beendigungsanforderung' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'TerminationRequestStatus'))
            Write-GovernanceDetailField -Indent 2 -Label 'Endverifikation' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'VerificationStatus'))
            Write-GovernanceDetailField -Indent 2 -Label 'Endstatus' -Value ([string] (Get-SafeProperty -InputObject $item -Name 'FinalRelationshipStatus'))

            if (-not [string]::IsNullOrWhiteSpace($outcomeReason)) {
                Write-GovernanceDetailField -Indent 2 -Label 'Grund' -Value $outcomeReason
            }
            elseif (-not [string]::IsNullOrWhiteSpace($eligibilityReason)) {
                Write-GovernanceDetailField -Indent 2 -Label 'Grund' -Value $eligibilityReason
            }

            $patchClientRequestId = ([string] (Get-SafeProperty -InputObject $item -Name 'PatchClientRequestId')).Trim()

            if (-not [string]::IsNullOrWhiteSpace($patchClientRequestId)) {
                Write-GovernanceDetailField -Indent 2 -Label 'client-request-id' -Value $patchClientRequestId
            }

            $patchRequestId = ([string] (Get-SafeProperty -InputObject $item -Name 'PatchRequestId')).Trim()

            if (-not [string]::IsNullOrWhiteSpace($patchRequestId)) {
                Write-GovernanceDetailField -Indent 2 -Label 'request-id' -Value $patchRequestId
            }

            $itemError = ([string] (Get-SafeProperty -InputObject $item -Name 'Error')).Trim()

            if (-not [string]::IsNullOrWhiteSpace($itemError)) {
                Write-GovernanceDetailField -Indent 2 -Label 'Fehler' -Value (Protect-SensitiveText -Value $itemError)
            }

            foreach ($itemDiagnostic in @(Get-SafeArray -InputObject $item -Name 'Diagnostics')) {
                Write-GovernanceDetailField -Indent 2 -Label 'Diagnose' -Value ([string] $itemDiagnostic)
            }
        }
    }
}

function Show-GovernanceOperationDetails {
    <#
    .SYNOPSIS
    Zeigt die operativen Ausgabedetails einer abgeschlossenen sichtbaren Menüoperation [1] bis [6].

    .DESCRIPTION
    Diese reine Darstellungsfunktion ist der gemeinsame Einstiegspunkt der interaktiven Ausgabedetails-Ansicht. Sie
    wählt anhand der sichtbaren Menünummer den passenden Detailrenderer und übergibt ausschließlich das bereits
    ermittelte strukturierte Ergebnis des abgeschlossenen Vorgangs. Sie führt keine Fachoperation aus, ruft Microsoft
    Graph nicht auf, authentifiziert keinen Member, aktiviert keine PIM-Rolle, wiederholt keinen Vorgang und verändert
    keine Ergebnisobjekte. Fehlt ein strukturiertes Ergebnis, erscheint ein klarer Hinweis; technische Fehler bleiben
    dem bestehenden Fehlerdialog mit [D] Diagnosedetails vorbehalten.

    .PARAMETER Selection
    Sichtbare Menüauswahl 1 bis 6.

    .PARAMETER OperationName
    Deutsche Bezeichnung der abgeschlossenen Menüoperation.

    .PARAMETER Outcome
    Deutsche Ergebnisbezeichnung aus Get-GovernanceCompletionOutcome.

    .PARAMETER Result
    Das bereits ermittelte strukturierte Ergebnis des abgeschlossenen Vorgangs.

    .PARAMETER Context
    Optionale Präsentationsmetadaten des Launchers, etwa Umfang, Statusfilter, Master-FQDN oder Template-Objekte.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die Funktion bleibt die einzige Weiche der Detailansicht; die operationsspezifischen Renderer enthalten keine
    Navigation und keine Fachlogik.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Selection,

        [Parameter(Mandatory)]
        [string] $OperationName,

        [AllowEmptyString()]
        [string] $Outcome = '',

        [AllowNull()]
        [object] $Result = $null,

        [AllowNull()]
        [object] $Context = $null
    )

    $title = 'AUSGABEDETAILS'
    Write-Log -Message ''
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text "Vorgang: $OperationName" -Wrap

    if (-not [string]::IsNullOrWhiteSpace($Outcome)) {
        Write-GovernanceMenuLine -Text "Ergebnis: $Outcome" -Wrap
    }

    # Das strukturierte Ergebnis des Launchers ist ein Umschlag mit Output. Nur wenn kein Umschlag vorliegt, wird der
    # übergebene Wert selbst als Ergebnismenge verwendet; ein leerer Umschlag bleibt bewusst leer.
    $hasOutputProperty = $false

    if ($null -ne $Result) {
        if ($Result -is [System.Collections.IDictionary]) {
            $hasOutputProperty = $Result.Contains('Output')
        }
        else {
            $hasOutputProperty = $null -ne $Result.PSObject.Properties['Output']
        }
    }

    $resultItems = if (-not $hasOutputProperty) {
        if ($null -eq $Result) { @() } else { @($Result) }
    }
    else {
        @(Get-SafeArray -InputObject $Result -Name 'Output')
    }

    # Fachliche Detailzeilen (-OperationalDetail) erscheinen ausschließlich innerhalb dieser Ansicht. Der Schalter wird
    # auch bei einem Abbruch zurückgesetzt, damit die normale Konsolenausgabe unverändert bleibt.
    $previousOperationalDetailOutput = $script:OperationalDetailOutput
    $script:OperationalDetailOutput = $true

    try {
        switch ($Selection) {
            '1' {
                Write-GovernanceOnboardingDetails -Result $resultItems
            }
            '2' {
                $templateItems = @(Get-SafeArray -InputObject $Context -Name 'Template')

                if ($templateItems.Count -eq 0) {
                    $templateItems = $resultItems
                }

                Write-GovernanceTemplateInventoryDetails -GoverningTenantFqdn ([string] (Get-SafeProperty -InputObject $Context -Name 'GoverningTenantFqdn' -Default '')) -Template $templateItems
            }
            '3' {
                # Mehrdeutige Member-Konfigurationen werden ausschließlich aus den bereits ermittelten Ergebnissen
                # abgeleitet; es findet keine zusätzliche Konfigurations- oder Graph-Abfrage statt.
                $ambiguousMembers = @(
                    $resultItems |
                        Where-Object {
                            [string] (Get-SafeProperty -InputObject $_ -Name 'MemberConfigurationState') -eq 'Mehrdeutig'
                        } |
                        Group-Object -Property MemberTenantFqdn |
                        ForEach-Object {
                            [pscustomobject]@{
                                MemberTenantFqdn = [string] $_.Name
                                ConfigurationError = 'Der Member ist in der Konfiguration mehrdeutig definiert.'
                            }
                        }
                )
                $inventoryParameters = @{
                    Member             = @(Get-SafeArray -InputObject $Context -Name 'Member')
                    RelationshipStatus = [string] (Get-SafeProperty -InputObject $Context -Name 'RelationshipStatus' -Default 'Active')
                    Relationship       = $resultItems
                    Scope              = [string] (Get-SafeProperty -InputObject $Context -Name 'Scope' -Default 'AllInMaster')
                    AmbiguousMembers   = $ambiguousMembers
                }
                $selectedMember = Get-SafeProperty -InputObject $Context -Name 'SelectedMember'

                if ($null -ne $selectedMember) {
                    $inventoryParameters.SelectedMember = $selectedMember
                }

                Write-GovernanceRelationshipInventoryDetails @inventoryParameters
            }
            '4' {
                Write-GovernanceComparisonDetails -Result $resultItems
            }
            '5' {
                Write-GovernanceMaintenanceUpdateDetails -Result $resultItems
            }
            '6' {
                Write-GovernanceRelationshipCleanupDetails -Result $resultItems
            }
            default {
                Write-Log -Wrap -Message 'Für diese Operation sind keine Ausgabedetails verfügbar.'
            }
        }
    }
    finally {
        $script:OperationalDetailOutput = $previousOperationalDetailOutput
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
    Aufruf fokussierter Skripte wartet niemals auf Benutzereingaben. Der kompakte Block zeigt Vorgang, Ergebnis,
    Textangaben und Zähler als Bezeichnung: Wert, aufeinanderfolgende Angaben gleicher Art stehen getrennt durch einen
    senkrechten Strich in einer Zeile. Leere oder ungültige Antworten werden wiederholt; Q wird in diesem Abschlussblock
    bewusst nicht angeboten. Mit -Compact entfällt der Abschlussblock vollständig und es bleibt ausschließlich die
    Navigation [D] Ausgabedetails und [H] Hauptmenü stehen; die Detailansicht bietet dort [Z] Zurück zur Übersicht an.

    .PARAMETER OperationName
    Deutsche Bezeichnung der tatsächlich abgeschlossenen Menüoperation.

    .PARAMETER Outcome
    Optionale deutsche Ergebnisbezeichnung aus Get-GovernanceCompletionOutcome. Sie erscheint direkt unter dem Vorgang
    als Zeile Ergebnis: ... und ersetzt keinen vorhandenen Zähler.

    .PARAMETER ResultCount
    Optionale bereits vom Launcher berechnete Anzahl der fachlichen Ausgabeobjekte.

    .PARAMETER ResultLabel
    Deutsche Bezeichnung der Anzahl, etwa Angezeigte Templates oder Verarbeitete Member.

    .PARAMETER Summary
    Optionale ausdrücklich vom Launcher bereitgestellte Zeilen aus Label und Count oder Value. Vorhandene Einträge
    ersetzen die einfache ResultCount-Zeile und ermöglichen unterschiedliche fachliche Zähler beziehungsweise Texte.
    Zähler mit dem Wert 0 werden nur dann ausgeblendet, wenn der Launcher sie als optional kennzeichnet; Pflichtzähler
    bleiben unabhängig vom Wert sichtbar.

    .PARAMETER HostUi
    Optionale Host-UI-Instanz für deterministische Offline-Pester-Tests.

    .PARAMETER Selection
    Optionale sichtbare Menünummer 1 bis 6. Sie aktiviert die Aktion [D] Ausgabedetails und wählt den passenden
    Detailrenderer. Ohne Selection bleibt der Abschlussblock unverändert und bietet nur [H] Hauptmenü an.

    .PARAMETER Result
    Optionales bereits ermitteltes strukturiertes Ergebnis des abgeschlossenen Vorgangs. Es wird ausschließlich lesend an
    Show-GovernanceOperationDetails übergeben und niemals verändert.

    .PARAMETER Context
    Optionale Präsentationsmetadaten des Launchers für die Detailansicht, etwa Umfang, Statusfilter, Master-FQDN,
    konfigurierte Member oder Template-Objekte.

    .PARAMETER DeploymentTemplate
    Optionales bereits vollständig gelesenes Template-Inventar der sichtbaren Option [2]. Ist es vorhanden, bietet der
    Abschlussblock zusätzlich [B] Nicht nachverfolgte Templates bereitstellen an. Die Aktion öffnet ausschließlich die
    rein lesende Template-Auswahl, führt nach einer gültigen Auswahl unmittelbar zum Bereitstellungsumfang und verwendet
    genau dieses Inventar, ohne einen weiteren Graph-Aufruf, eine erneute Anmeldung oder eine PIM-Aktivierung auszulösen.

    .PARAMETER DeploymentConfiguredMember
    Optionale strikte Member-Metadaten aus Get-GovernanceStrictConfiguredMember für die rein lesende Zielauswahl.

    .PARAMETER DeploymentTenantGroup
    Optionale konfigurierte Tenant-Gruppen aus Get-TenantGroupList für die rein lesende Gruppenauswahl.

    .PARAMETER DeploymentOnboardingCandidate
    Optionaler bereits ermittelter Onboarding-Zustand. Fehlt er, werden alle Member als nicht verifiziert
    ausgeschlossen; es wird nie behauptet, ein Member sei onboardet.

    .PARAMETER DeploymentSessionContext
    Optionaler Toolkit-Sitzungskontext. Er wird ausschließlich dazu verwendet, den vollständigen Master001-
    Beziehungsbestand für den autoritativen Onboarding-Zustand der Zielauswahl bei Bedarf genau einmal zu lesen. Ohne
    diesen Kontext bleibt der Onboarding-Zustand unverifiziert; es wird nie behauptet, ein Member sei onboardet.

    .PARAMETER Compact
    Blendet den redundanten Abschlussblock aus und zeigt ausschließlich die Navigation. Der Schalter ist ausschließlich für
    die erfolgreichen, rein lesenden Operationen [2], [3] und [4] vorgesehen, deren vollständige Ausgabe bereits
    unmittelbar davor steht. Bei Option [4] zeigt der Vergleichsbericht bereits Memberzähler, Handlungsbedarf,
    Ausnahmebefunde und den UntrackedTenant-Befund; ein zweiter Abschlussblock würde dieselben Angaben wiederholen.
    Fehler- und Unvollständigkeitsmeldungen bleiben unabhängig davon sichtbar, weil fehlerhafte oder unvollständige
    Läufe den Kompaktzweig des Launchers nicht erreichen und über den bestehenden Fehlerdialog mit [D] Diagnosedetails
    laufen.

    .OUTPUTS
    Kein Rückgabewert. Kehrt erst nach Eingabe h oder H zurück und zeigt anschließend die Hauptmenü-Überschrift.

    .NOTES
    Führt weder Authentifizierung noch Graph-Aufrufe aus und verändert keine Ergebnis- oder Sitzungsobjekte. Label und
    Wert werden zentral in genau dieser Funktion mit einem Leerzeichen nach dem Doppelpunkt formatiert; lange Zeilen
    werden an Wortgrenzen umgebrochen und nie gekürzt. Die Aktion [D] Ausgabedetails wechselt ausschließlich zwischen
    Zusammenfassung und Detailansicht; sie wiederholt keinen Vorgang und startet keine Anmeldung. Die Aktion [B] ist
    ausschließlich für die sichtbare Option [2] vorgesehen und bleibt für alle anderen Optionen abwesend.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $OperationName,

        [AllowEmptyString()]
        [string] $Outcome = '',

        [AllowNull()]
        [object] $ResultCount = $null,

        [string] $ResultLabel = 'Angezeigte Ergebnisse',

        [AllowEmptyCollection()]
        [object[]] $Summary = @(),

        [AllowNull()]
        [object] $HostUi = $null,

        [AllowEmptyString()]
        [string] $Selection = '',

        [AllowNull()]
        [object] $Result = $null,

        [AllowNull()]
        [object] $Context = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $DeploymentTemplate = $null,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $DeploymentConfiguredMember = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $DeploymentTenantGroup = @(),

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $DeploymentOnboardingCandidate = @(),

        [AllowNull()]
        [object] $DeploymentSessionContext = $null,

        [switch] $Compact
    )

    $title = 'AUSGABE ABGESCHLOSSEN'
    $detailsAvailable = $Selection -in @('1', '2', '3', '4', '5', '6')

    # [B] gehört ausschließlich zur sichtbaren Option [2] und nur dann, wenn der Launcher das bereits vollständig gelesene
    # Inventar übergibt. Die Auswahlbarkeit wird genau einmal über die bestehende Auswahlfunktion bestimmt; es entsteht
    # keine zweite Zulässigkeitsprüfung und kein zusätzlicher Graph-Aufruf. Ohne auswählbares nicht nachverfolgtes
    # Template bleibt [B] abwesend, damit der Operator keinen leeren Auswahlbildschirm erreicht.
    $deploymentAvailable = $false

    if ($Selection -eq '2' -and $null -ne $DeploymentTemplate) {
        $deploymentCandidate = Get-GovernanceTemplateDeploymentCandidate -Template @($DeploymentTemplate)
        $deploymentAvailable = @($deploymentCandidate.Selectable).Count -gt 0
    }

    # Der Rückfall auf ResultCount wird vor dem Skriptblock ermittelt, weil $PSBoundParameters innerhalb eines
    # Skriptblocks nicht die Parameter dieser Funktion enthält.
    $resultCountSupplied = $PSBoundParameters.ContainsKey('ResultCount') -and $null -ne $ResultCount

    # Die Zusammenfassung wird als Skriptblock gekapselt, damit die Detailansicht ohne erneute Fachoperation und ohne
    # erneute Graph-Abfrage beliebig oft zur Zusammenfassung zurückkehren kann.
    $writeSummary = {
        # Im Kompaktmodus steht die vollständige Inventarausgabe bereits unmittelbar davor. Der Abschlussblock würde
        # dieselben Zähler und dieselbe Erfolgsmeldung wiederholen und wird deshalb vollständig ausgelassen.
        if (-not $Compact) {
            Write-Log -Message ''
            Write-GovernanceMenuLine -Text $title -Color 'Cyan'
            Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
            Write-GovernanceMenuLine -Text "Vorgang: $OperationName" -Wrap

            if (-not [string]::IsNullOrWhiteSpace($Outcome)) {
                Write-GovernanceMenuLine -Text "Ergebnis: $Outcome" -Wrap
            }
        }

        # Angaben mit Zahlenwert und Textangaben getrennt sammeln, damit jeweils gleichartige Angaben eine Zeile teilen.
        # Eine if-Anweisung entrollt ein einelementiges Array zum Skalar; deshalb wird die Sammlung ausdrücklich als
        # Array geführt.
        $entries = [System.Collections.Generic.List[object]]::new()
        $summaryItems = @()

        if (-not $Compact) {
            $summaryItems = @($Summary | Where-Object { $null -ne $_ })
        }

        if ($summaryItems.Count -gt 0) {
            foreach ($summaryItem in $summaryItems) {
                $summaryLabel = [string] (Get-SafeProperty -InputObject $summaryItem -Name 'Label' -Default '')
                $summaryValue = Get-SafeProperty -InputObject $summaryItem -Name 'Value'

                if ($null -eq $summaryValue) {
                    $summaryValue = [int] (Get-SafeProperty -InputObject $summaryItem -Name 'Count' -Default 0)
                }

                # Optionale Nullzähler werden ausgeblendet; Pflichtzähler bleiben unabhängig vom Wert sichtbar.
                $isOptional = [bool] (Get-SafeProperty -InputObject $summaryItem -Name 'Optional' -Default $false)

                if ($isOptional -and [string] $summaryValue -eq '0') {
                    continue
                }

                $entries.Add([pscustomobject]@{
                        Text    = "${summaryLabel}: $summaryValue"
                        IsCount = ($summaryValue -is [int] -or $summaryValue -is [long])
                    })
            }
        }
        elseif ($resultCountSupplied -and -not $Compact) {
            $entries.Add([pscustomobject]@{ Text = "${ResultLabel}: $([int] $ResultCount)"; IsCount = $true })
        }

        $pending = [System.Collections.Generic.List[string]]::new()
        $pendingIsCount = $false
        $writePending = {
            if ($pending.Count -gt 0) {
                $perLine = if ($pendingIsCount) { 0 } else { 2 }

                foreach ($packedLine in @(Format-GovernanceCounterLine -Item $pending.ToArray() -MaxPerLine $perLine -Flat)) {
                    Write-GovernanceMenuLine -Text $packedLine -Wrap
                }

                $pending.Clear()
            }
        }

        foreach ($entry in $entries) {
            if ($pending.Count -gt 0 -and $entry.IsCount -ne $pendingIsCount) {
                & $writePending
            }

            $pendingIsCount = [bool] $entry.IsCount
            $pending.Add([string] $entry.Text)
        }

        & $writePending

        # Genau eine Leerzeile trennt die Inventarausgabe von der Navigation. Im Kompaktmodus steht das Inventar bereits
        # unmittelbar davor; im Abschlussblock trennt dieselbe Leerzeile die Zähler von den Aktionen.
        Write-Log -Message ''

        if ($deploymentAvailable) {
            Write-GovernanceMenuLine -Text '[B] Nicht nachverfolgte Templates bereitstellen'
        }

        if ($detailsAvailable) {
            Write-GovernanceMenuLine -Text '[D] Ausgabedetails'
        }

        Write-GovernanceMenuLine -Text '[H] Hauptmenü'
    }

    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    # Zusammenfassung und Detailansicht wechseln sich beliebig oft ab; nur H beendet die Pause. Leere und ungültige
    # Antworten bleiben korrigierbar. Die Detailansicht wiederholt keinen Vorgang und startet keine Anmeldung.
    while ($true) {
        & $writeSummary

        while ($true) {
            Write-Log -Symbol Wait -Message 'Auswahl:'
            $answer = if ($null -eq ($rawAnswer = $ui.ReadLine())) { '' } else { ([string] $rawAnswer).Trim() }

            if ($answer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
                Show-GovernanceMainMenuSeparator
                return
            }

            if ($deploymentAvailable -and $answer.Equals('B', [System.StringComparison]::OrdinalIgnoreCase)) {
                # Die Auswahl verwendet ausschließlich das bereits vollständig gelesene Inventar. Es entsteht kein
                # Graph-Aufruf, keine Anmeldung, keine PIM-Aktivierung und keine Bereitstellung.
                $deploymentSelectionParameters = @{
                    Template            = @($DeploymentTemplate)
                    ConfiguredMember    = @($DeploymentConfiguredMember)
                    TenantGroup         = @($DeploymentTenantGroup)
                    OnboardingCandidate = @($DeploymentOnboardingCandidate)
                    SessionContext      = $DeploymentSessionContext
                    HostUi              = $HostUi
                }
                $deploymentOutcome = Show-GovernanceTemplateDeploymentSelection @deploymentSelectionParameters

                # Hat der Operator im Bereitstellungsergebnis [H] gewählt, ist das Hauptmenü bereits gezeigt. Der
                # Abschlussblock der Option [2] darf danach nicht erneut erscheinen, sonst entsteht ein zweiter,
                # falscher Hauptmenü-Zwischenschritt.
                if ($deploymentOutcome -eq 'MainMenu') {
                    return
                }

                # Nach der Rückkehr erscheint wieder derselbe Abschlussblock mit denselben Angaben.
                break
            }

            if ($detailsAvailable -and $answer.Equals('D', [System.StringComparison]::OrdinalIgnoreCase)) {
                $detailParameters = @{
                    Selection     = $Selection
                    OperationName = $OperationName
                    Outcome       = $Outcome
                    Result        = $Result
                    Context       = $Context
                }
                Show-GovernanceOperationDetails @detailParameters

                # Nach den Details erscheint wieder die vorherige Ansicht: im Kompaktmodus die Inventarausgabe mit ihrer
                # Navigation, sonst der Abschlussblock mit denselben Angaben.
                Write-Log -Message ''
                Write-GovernanceMenuLine -Text $(if ($Compact) { '[Z] Zurück zur Übersicht' } else { '[Z] Zurück zur Zusammenfassung' })
                Write-GovernanceMenuLine -Text '[H] Hauptmenü'

                while ($true) {
                    Write-Log -Symbol Wait -Message 'Auswahl:'
                    $detailAnswer = if ($null -eq ($rawDetailAnswer = $ui.ReadLine())) {
                        ''
                    }
                    else {
                        ([string] $rawDetailAnswer).Trim()
                    }

                    if ($detailAnswer.Equals('H', [System.StringComparison]::OrdinalIgnoreCase)) {
                        Show-GovernanceMainMenuSeparator
                        return
                    }

                    if ($detailAnswer.Equals('Z', [System.StringComparison]::OrdinalIgnoreCase)) {
                        break
                    }

                    Write-Log -Level WARN -Message $(
                        if ($Compact) {
                            'Bitte [Z] für die Übersicht oder [H] für das Hauptmenü eingeben.'
                        }
                        else {
                            'Bitte [Z] für die Zusammenfassung oder [H] für das Hauptmenü eingeben.'
                        }
                    )
                }

                break
            }

            if ($deploymentAvailable -and $detailsAvailable) {
                Write-Log -Level WARN -Message (
                    'Bitte [B] für die Template-Auswahl, [D] für die Ausgabedetails oder [H] für das Hauptmenü eingeben.'
                )
            }
            elseif ($deploymentAvailable) {
                Write-Log -Level WARN -Message (
                    'Bitte [B] für die Template-Auswahl oder [H] für das Hauptmenü eingeben.'
                )
            }
            elseif ($detailsAvailable) {
                Write-Log -Level WARN -Message 'Bitte [D] für die Ausgabedetails oder [H] für das Hauptmenü eingeben.'
            }
            else {
                Write-Log -Level WARN -Message 'Bitte [H] eingeben, um zum Hauptmenü zurückzukehren.'
            }
        }
    }
}

function Write-GovernanceToolkitHeader {
    <#
    .SYNOPSIS
    Zeigt den bestätigten Master001-Kontext des Toolkits kompakt mit Master, Member-Anzahl, Konto und Rolle(n) an.

    .DESCRIPTION
    Diese reine Darstellungsfunktion wird von Start-GovernanceToolkit.ps1 genau nach erfolgreicher Master-Anmeldung und
    Rollenvorbereitung und vor dem ersten Anzeigen des Hauptmenüs aufgerufen. Sie liest ausschließlich den bereits
    authentifizierten Master001-Kontext im Arbeitsspeicher, ruft keine Microsoft-Graph-Ressource auf und verändert
    weder Tenant-Zustand noch Sitzungsobjekte. Der kompakte Kopf besteht aus dem Titel mit Unterstreichung sowie den
    Zeilen "Master: FQDN | Member: Anzahl" und "Konto: Konto | Rolle: Rolle (Zuweisung)". Eine dauerhaft aktive
    Zuweisung erscheint als "dauerhaft aktiv", eine zeitlich begrenzte Aktivierung mit Start- und Endzeit in Ortszeit.
    Sind mehrere relevante Rollen aktiv, steht jede Rolle mit eigener Zuweisungsangabe in der Rollenangabe. Die
    PowerShell-Version erscheint nur mit -Diagnostic.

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
    $title = 'TOOLKIT FÜR GOVERNANCE-BEZIEHUNGEN'

    # Titel und Master-/Kontokontext aus dem erfolgreichen Startup-Kontext ausgeben.
    Write-GovernanceMenuLine -Text $title -Color 'Cyan'
    Write-GovernanceMenuLine -Text ('-' * $title.Length) -Color 'DarkGray'
    Write-GovernanceMenuLine -Text "Master: $($SessionContext.GoverningTenantFqdn) | Member: $memberCount" -Wrap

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
    $roleTexts = [System.Collections.Generic.List[string]]::new()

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

        $assignmentText = if ($null -ne $selectedEntry -and $null -eq $selectedEntry.EndUtc) {
            'dauerhaft aktiv'
        }
        elseif ($null -ne $selectedEntry -and $null -ne $selectedEntry.StartUtc -and $null -ne $selectedEntry.EndUtc) {
            $startLocal = ([DateTime] $selectedEntry.StartUtc).ToLocalTime()
            $endLocal = ([DateTime] $selectedEntry.EndUtc).ToLocalTime()
            'aktiviert {0:HH:mm}–{1:HH:mm} Uhr' -f $startLocal, $endLocal
        }
        else {
            'aktiv, Zeitwerte nicht verfügbar'
        }

        $roleTexts.Add("$($roleGroup.Name) ($assignmentText)")
    }

    $roleValue = if ($roleTexts.Count -gt 0) { $roleTexts -join '; ' } else { 'unbekannt' }
    $accountItems = @("Konto: $($masterSession.Account)", "Rolle: $roleValue")

    foreach ($accountLine in @(Format-GovernanceCounterLine -Item $accountItems -MaxPerLine 2 -Flat)) {
        Write-GovernanceMenuLine -Text $accountLine -Wrap
    }

    Write-GovernanceTrace -Category PHASE -Message "PowerShell $PowerShellVersion"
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

function Get-GovernanceTemplateStateLabel {
    <#
    .SYNOPSIS
    Liefert die deutsche Bezeichnung eines Template-Verwaltungszustands für die Konsole.

    .DESCRIPTION
    Diese reine Hilfsfunktion bildet die fünf globalen Zustände UnknownTemplateData, DefaultTemplate,
    MalformedManagedTemplate, ManagedTemplate und UntrackedTemplate auf die Operatorbezeichnungen Verwaltet,
    Nicht nachverfolgt, System und Fehlerhafte Daten (verwaltet oder unbekannt) ab. Sie ruft Microsoft Graph nicht auf.

    .PARAMETER State
    Der Template-Verwaltungszustand.

    .OUTPUTS
    System.String. Die deutsche Bezeichnung; unbekannte Werte werden unverändert zurückgegeben.

    .NOTES
    Die englischen Zustandsnamen bleiben in den Zählern sichtbar, damit Konsole und Ergebnisobjekte übereinstimmen.
    #>
    param(
        [AllowEmptyString()]
        [string] $State
    )

    switch ($State) {
        'ManagedTemplate' { return 'Verwaltet' }
        'UntrackedTemplate' { return 'Nicht nachverfolgt' }
        'DefaultTemplate' { return 'System' }
        'MalformedManagedTemplate' { return 'Fehlerhafte Daten, verwaltet' }
        'UnknownTemplateData' { return 'Fehlerhafte Daten, unbekannt' }
        default { return $State }
    }
}

function Write-GovernanceTemplateDetail {
    <#
    .SYNOPSIS
    Gibt ein einzelnes Governance-Policy-Template mit Zusammenfassung, Rollen- und Anwendungszuweisungen aus.

    .DESCRIPTION
    Diese Darstellungsfunktion schreibt Name, Template-ID, Beschreibung, Version, bei verwalteten Templates Tier und Teil,
    sowie sämtliche delegierte Rollen und Anwendungszuweisungen eines Templates über Write-Log. Fehlerhafte Templates
    zeigen zusätzlich den Grund an. Eine von Graph gelieferte leere Sammlung wird von einer nicht gelieferten oder
    ungültigen Sammlung getrennt dargestellt. Es erfolgt kein Graph-Aufruf und das Template bleibt unverändert.

    .PARAMETER Template
    Das anzuzeigende Template-Objekt aus Get-ManagedTemplate oder Get-GovernanceTemplateInventory.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Wird von Write-GovernanceTemplateList je Template aufgerufen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template
    )

    # Die Zuweisungssammlungen direkt am Template lesen; der Launcher und diese Darstellung verändern sie nicht.
    $roleAssignments = @(Get-SafeArray -InputObject $Template -Name 'delegatedAdministrationRoleAssignments')
    $applicationAssignments = @(Get-SafeArray -InputObject $Template -Name 'multiTenantApplicationsToProvision')
    $displayName = [string] (Get-SafeProperty -InputObject $Template -Name 'DisplayName')
    $templateId = [string] (Get-SafeProperty -InputObject $Template -Name 'Id')
    $description = [string] (Get-SafeProperty -InputObject $Template -Name 'Description')
    $version = Get-SafeProperty -InputObject $Template -Name 'Version'
    $tier = Get-SafeProperty -InputObject $Template -Name 'Tier'
    $part = Get-SafeProperty -InputObject $Template -Name 'Part'
    $state = [string] (Get-SafeProperty -InputObject $Template -Name 'TemplateManagementState')
    $roleAvailableValue = Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsAvailable'
    $roleAvailable = if ($null -eq $roleAvailableValue) { $true } else { [bool] $roleAvailableValue }
    $roleState = [string] (Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsState')
    $roleIssue = [string] (Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsIssue')
    $applicationAvailableValue = Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsAvailable'
    $applicationAvailable = if ($null -eq $applicationAvailableValue) { $true } else { [bool] $applicationAvailableValue }
    $applicationState = [string] (Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsState')
    $applicationIssue = [string] (Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsIssue')
    $titleText = if ([string]::IsNullOrWhiteSpace($displayName)) { '(ohne Anzeigenamen)' } else { $displayName }

    Write-Log -Message ''
    Write-Log -Message $titleText
    Write-Log -Message ('-' * [Math]::Max(1, $titleText.Length))
    Write-Log -Indent 1 -Message "Template-ID: $(if ([string]::IsNullOrWhiteSpace($templateId)) { '(keine)' } else { $templateId })"

    if ($state -eq 'MalformedManagedTemplate') {
        Write-Log -Indent 1 -Message 'Hinweis: Der Name entspricht der Konvention, die Template-ID ist jedoch ungültig.'
    }
    elseif ($state -eq 'UnknownTemplateData') {
        Write-Log -Indent 1 -Message 'Hinweis: Das Template liefert keine nutzbare Template-ID.'
    }

    if (-not [string]::IsNullOrWhiteSpace($description)) {
        Write-Log -Indent 1 -Message "Beschreibung: $description"
    }

    $propertyCounters = [System.Collections.Generic.List[string]]::new()
    $propertyCounters.Add("Version: $(Get-VersionText -Value $version)")

    if ($null -ne $tier) {
        $propertyCounters.Add("Tier: $tier")
    }

    if ($null -ne $part) {
        $propertyCounters.Add("Teil: $part")
    }

    Write-GovernanceCounterLine -Indent 1 -Item $propertyCounters.ToArray()
    $assignmentCounters = @(
        if ($roleAvailable) { "Rollenzuweisungen: $($roleAssignments.Count)" } else { 'Rollenzuweisungen: nicht verfügbar' }
        if ($applicationAvailable) { "Anwendungszuweisungen: $($applicationAssignments.Count)" } else { 'Anwendungszuweisungen: nicht verfügbar' }
    )
    Write-GovernanceCounterLine -Indent 1 -Item $assignmentCounters

    if ($roleAvailable) {
        Write-Log -Message "Rollenzuweisungen ($($roleAssignments.Count)):"

        if ($roleAssignments.Count -eq 0) {
            Write-Log -Indent 1 -Message 'Keine Rollenzuweisungen vorhanden.'
        }
        else {
            for ($roleIndex = 0; $roleIndex -lt $roleAssignments.Count; $roleIndex++) {
                Write-GovernanceTemplateRoleAssignment -Assignment $roleAssignments[$roleIndex] -Position ($roleIndex + 1)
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

function Write-GovernanceTemplateList {
    <#
    .SYNOPSIS
    Gibt gelesene Governance-Policy-Templates aus Master001 übersichtlich auf der Konsole aus, ohne sie zu verändern.

    .DESCRIPTION
    Diese Darstellungsfunktion bereitet die Ergebnisse von Get-GovernanceTemplate.ps1 für den Operator auf der Konsole
    und in der Logdatei auf. Im Umfang Managed zeigt sie wie bisher nur die verwalteten Templates. Im Umfang All zeigt sie
    das vollständige Inventar mit Zählern je Zustand und den Abschnitten Verwaltet (Bnk/Atr/Rss), Nicht nachverfolgt,
    System (default) und Fehlerhafte Daten. Wurden Templates durch einen Präfix- oder Member-Filter oder durch den Umfang
    nicht angezeigt, nennt sie deren Anzahl und die Aufteilung nach Zustand. Im Normalmodus erscheint je Template genau
    eine Zeile mit Name, Version, Rollen- und Anwendungsanzahl; nicht verfügbare Zuweisungen werden als "Nicht verfügbar"
    ausgewiesen, fehlerhafte Templates erhalten einen kurzen Warnhinweis. Mit -Detailed werden die vollständigen
    Template-Details inklusive Rollen-, Gruppen-, Anwendungs- und Berechtigungsinformationen gerendert; dieser Schalter
    ist für die spätere interaktive Ausgabedetails-Ansicht vorbereitet und wird vom öffentlichen -Diagnostic nicht
    gesetzt. Es erfolgt kein zusätzlicher Graph-Aufruf.

    .PARAMETER GoverningTenantFqdn
    Der FQDN des abgefragten Master001-Tenants.

    .PARAMETER Template
    Die anzuzeigenden Template-Objekte aus Get-ManagedTemplate oder Get-GovernanceTemplateInventory einschließlich ihrer
    beiden verschachtelten Graph-Zuweisungssammlungen.

    .PARAMETER Scope
    Managed zeigt nur verwaltete Templates; All zeigt zusätzlich Zähler und die Abschnitte Nicht nachverfolgt, System und
    Fehlerhafte Daten.

    .PARAMETER OmittedTemplate
    Inventar-Templates, die wegen eines Filters oder des Umfangs nicht angezeigt werden. Sie fließen in die Zähler des
    Umfangs All ein und werden als ausgelassen ausgewiesen.

    .PARAMETER FilterText
    Beschreibung des aktiven Filters (zum Beispiel Präfix Bnk) für den Hinweis auf ausgelassene Templates.

    .PARAMETER Detailed
    Mit Detailed werden je Template die vollständigen Detailinformationen (Rollen, Gruppen, Anwendungen, Berechtigungen)
    gerendert. Ohne Detailed erscheint je Template genau eine kompakte Zeile. Der Schalter ist für die spätere
    interaktive Ausgabedetails-Ansicht vorbereitet und wird vom öffentlichen -Diagnostic nicht mehr gesetzt.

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
        [object[]] $Template = @(),

        [ValidateSet('Managed', 'All')]
        [string] $Scope = 'Managed',

        [AllowEmptyCollection()]
        [object[]] $OmittedTemplate = @(),

        [string] $FilterText = '',

        [switch] $Detailed
    )

    $items = @($Template | Where-Object { $null -ne $_ })
    $omitted = @($OmittedTemplate | Where-Object { $null -ne $_ })

    if ($Scope -eq 'All') {
        $templateLabel = if ($items.Count -eq 1) { 'Governance-Policy-Template' } else { 'Governance-Policy-Templates' }
        Write-Log -Symbol Info -Wrap -Message "Master ${GoverningTenantFqdn}: $($items.Count) $templateLabel im Inventar angezeigt."
    }
    else {
        $templateLabel = if ($items.Count -eq 1) { 'verwaltetes Governance-Policy-Template' } else { 'verwaltete Governance-Policy-Templates' }
        Write-Log -Symbol Info -Wrap -Message "Master ${GoverningTenantFqdn}: $($items.Count) $templateLabel gelesen."
    }

    if ($Scope -eq 'All') {
        $stateCounts = [ordered]@{}

        foreach ($state in $script:TemplateManagementStates) {
            $stateCounts[$state] = 0
        }

        foreach ($item in @($items) + @($omitted)) {
            $state = [string] (Get-SafeProperty -InputObject $item -Name 'TemplateManagementState' -Default 'UntrackedTemplate')

            if ($stateCounts.Contains($state)) {
                $stateCounts[$state]++
            }
        }

        Write-Log -Message ''
        Write-Log -Wrap -Message 'TEMPLATE-INVENTAR'
        Write-Log -Wrap -Message '-----------------'

        # Fehlerzähler mit dem Wert 0 belegen nur Platz. Sie erscheinen ausschließlich dann, wenn tatsächlich
        # fehlerhafte oder unbekannte Template-Daten vorliegen; die vollständige Statistik bleibt in den
        # Ergebnisobjekten unverändert erhalten.
        $stateCounters = [System.Collections.Generic.List[string]]::new()
        $stateCounters.Add("Templates: $($items.Count + $omitted.Count)")

        foreach ($state in @('ManagedTemplate', 'UntrackedTemplate', 'DefaultTemplate')) {
            $stateCounters.Add("$(Get-GovernanceTemplateStateLabel -State $state): $($stateCounts[$state])")
        }

        foreach ($errorState in @('MalformedManagedTemplate', 'UnknownTemplateData')) {
            if ([int] $stateCounts[$errorState] -gt 0) {
                $stateCounters.Add("$(Get-GovernanceTemplateStateLabel -State $errorState): $($stateCounts[$errorState])")
            }
        }

        Write-GovernanceCounterLine -Item $stateCounters.ToArray()
    }

    if ($omitted.Count -gt 0) {
        $omittedParts = foreach ($state in @('ManagedTemplate', 'UntrackedTemplate', 'DefaultTemplate', 'MalformedManagedTemplate', 'UnknownTemplateData')) {
            $stateCount = @($omitted | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'TemplateManagementState') -eq $state }).Count

            if ($stateCount -gt 0) {
                $label = if ($state -eq 'ManagedTemplate') { 'Verwaltet (andere Gruppen)' } else { Get-GovernanceTemplateStateLabel -State $state }
                "$stateCount $label"
            }
        }
        $reason = if ([string]::IsNullOrWhiteSpace($FilterText)) { "Umfang $Scope" } else { "Filter $FilterText" }
        $hint = if ($Scope -eq 'Managed') { ' Mit -TemplateScope All erscheint das vollständige Inventar.' } else { '' }
        Write-Log -Symbol Info -Wrap -Message "Nicht angezeigt ($reason): $($omitted.Count) Template(s) - $($omittedParts -join ', ').$hint"
    }

    # Im Umfang Managed bleiben die bisherigen Detailzeilen unverändert; Abschnitte entstehen nur im Umfang All.
    $sections = if ($Scope -eq 'All') {
        @(
            [pscustomobject]@{ Title = 'VERWALTET (Bnk/Atr/Rss)'; State = @('ManagedTemplate') }
            [pscustomobject]@{ Title = 'NICHT NACHVERFOLGT'; State = @('UntrackedTemplate') }
            [pscustomobject]@{ Title = 'SYSTEM (default)'; State = @('DefaultTemplate') }
            [pscustomobject]@{ Title = 'FEHLERHAFTE DATEN'; State = @('MalformedManagedTemplate', 'UnknownTemplateData') }
        )
    }
    else {
        @([pscustomobject]@{ Title = ''; State = @() })
    }

    foreach ($section in $sections) {
        $sectionItems = @(
            if (@($section.State).Count -eq 0) {
                $items
            }
            else {
                $items | Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'TemplateManagementState') -in @($section.State) }
            }
        )

        if ($sectionItems.Count -eq 0) {
            continue
        }

        if (-not [string]::IsNullOrWhiteSpace([string] $section.Title)) {
            Write-Log -Message ''
            Write-Log -Wrap -Message ([string] $section.Title)
            Write-Log -Wrap -Message ('=' * ([string] $section.Title).Length)
        }

        if ($Detailed) {
            foreach ($item in $sectionItems) {
                Write-GovernanceTemplateDetail -Template $item
            }
        }
        else {
            foreach ($item in $sectionItems) {
                Write-GovernanceTemplateCompactLine -Template $item
            }
        }
    }
}

function Write-GovernanceTemplateCompactLine {
    <#
    .SYNOPSIS
    Gibt ein einzelnes Governance-Policy-Template als kompakte einzeilige Zusammenfassung aus.

    .DESCRIPTION
    Diese Darstellungsfunktion wird von Write-GovernanceTemplateList im Normalmodus je Template aufgerufen. Sie schreibt
    genau eine Zeile mit Anzeigename, Version, Rollen- und Anwendungsanzahl. Nicht verfügbare Zuweisungen werden als
    "Nicht verfügbar" ausgewiesen, fehlerhafte Templates erhalten einen kurzen Warnhinweis. Es erfolgt kein Graph-Aufruf
    und das Template-Objekt bleibt unverändert.

    .PARAMETER Template
    Das anzuzeigende Template-Objekt aus Get-ManagedTemplate oder Get-GovernanceTemplateInventory.

    .OUTPUTS
    Kein Rückgabewert. Schreibt ausschließlich über Write-Log.

    .NOTES
    Die kompakte Zeile ersetzt die ausführliche Detaildarstellung im Normalmodus; mit -Diagnostic ruft
    Write-GovernanceTemplateList stattdessen Write-GovernanceTemplateDetail auf.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Template
    )

    $displayName = [string] (Get-SafeProperty -InputObject $Template -Name 'DisplayName')
    $templateId = [string] (Get-SafeProperty -InputObject $Template -Name 'Id')
    $version = Get-SafeProperty -InputObject $Template -Name 'Version'
    $state = [string] (Get-SafeProperty -InputObject $Template -Name 'TemplateManagementState')
    $roleAvailableValue = Get-SafeProperty -InputObject $Template -Name 'RoleAssignmentsAvailable'
    $roleAvailable = if ($null -eq $roleAvailableValue) { $true } else { [bool] $roleAvailableValue }
    $roleAssignments = @(Get-SafeArray -InputObject $Template -Name 'delegatedAdministrationRoleAssignments')
    $applicationAvailableValue = Get-SafeProperty -InputObject $Template -Name 'ApplicationAssignmentsAvailable'
    $applicationAvailable = if ($null -eq $applicationAvailableValue) { $true } else { [bool] $applicationAvailableValue }
    $applicationAssignments = @(Get-SafeArray -InputObject $Template -Name 'multiTenantApplicationsToProvision')

    $nameText = if ([string]::IsNullOrWhiteSpace($displayName)) {
        if ([string]::IsNullOrWhiteSpace($templateId)) { '(ohne Anzeigenamen)' } else { $templateId }
    }
    else {
        $displayName
    }

    $roleText = if ($roleAvailable) { "Rollen: $($roleAssignments.Count)" } else { 'Rollen: Nicht verfügbar' }
    $applicationText = if ($applicationAvailable) { "Apps: $($applicationAssignments.Count)" } else { 'Apps: Nicht verfügbar' }

    Write-Log -Wrap -Message "$nameText | v$(Get-VersionText -Value $version) | $roleText | $applicationText"

    if ($state -in @('MalformedManagedTemplate', 'UnknownTemplateData')) {
        $reasonText = if ($state -eq 'MalformedManagedTemplate') {
            'Der Name entspricht der Konvention, die Template-ID ist jedoch ungültig.'
        }
        else {
            'Das Template liefert keine nutzbare Template-ID.'
        }
        $idText = if ([string]::IsNullOrWhiteSpace($templateId)) { '(keine)' } else { $templateId }
        Write-Log -Symbol Warning -Wrap -Message "$nameText | Template-ID: $idText"
        Write-Log -Indent 1 -Wrap -Message "Grund: $reasonText"
    }
}

function Write-GovernanceRelationshipList {
    <#
    .SYNOPSIS
    Gibt gefilterte Governance-Beziehungen aus Master001 als skalierbare deutsche Übersicht und kompakte Detailansicht aus.

    .DESCRIPTION
    Diese Darstellungsfunktion zeigt für Get-GovernanceRelationship.ps1 eine kompakte Zusammenfassung des Master-, Member-
    und Statusfilters sowie jede bereits lokal gefilterte Beziehung mit Template, Version, Status, vollständiger
    Beziehungs-ID, Member und Tenant-ID. Policy-ID und Erstellungszeit erscheinen nur mit -Diagnostic. Template-Namen
    werden aus den bereits geladenen Master001-Templates oder optionalen Snapshot-Feldern aufgelöst. Fehlt das Template
    einer beendeten historischen Beziehung, wird dies klar gekennzeichnet. Die Funktion ruft Microsoft Graph nicht auf
    und verändert weder Graph- noch Rückgabeobjekte.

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

    # Vor der Detailausgabe eine konstante, kompakte Zusammenfassung in wenigen Zeilen anzeigen.
    Write-Log -Message ''
    Write-Log -Message 'BEZIEHUNGEN'
    Write-Log -Message '-----------'
    Write-Log -Wrap -Message "Master: $GoverningTenantFqdn | Filter: $statusText | Beziehungen: $($items.Count)"

    if ($GovernedTenantFqdn) {
        $memberHeading = if ([string]::Equals($memberLabel, $GovernedTenantFqdn, [System.StringComparison]::OrdinalIgnoreCase)) {
            "Member: $GovernedTenantFqdn"
        }
        else {
            "Member: $memberLabel | $GovernedTenantFqdn"
        }
        Write-Log -Wrap -Message $memberHeading
        Write-Log -Message "Tenant-ID: $GovernedTenantId"
    }
    else {
        Write-Log -Message 'Member: Alle konfigurierten Member'
    }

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

        $versionText = if ($null -eq $policy.Version) { 'Version unbekannt' } else { "v$($policy.Version)" }

        # Normalansicht: Template, Version, Status, Beziehungs-ID und Tenant; weitere Metadaten als fachliche Detailzeilen.
        Write-Log -Wrap -WrapIndent 5 -Message "[$($index + 1)] $templateName | $versionText | $status"
        Write-Log -Indent 1 -Message "ID: $id"
        Write-Log -Indent 1 -Wrap -WrapIndent 4 -Message "Member: $memberText | Tenant-ID: $governedId"
        Write-Log -Indent 1 -OperationalDetail -Message "Template-ID: $($policy.PolicyId)"
        Write-Log -Indent 1 -OperationalDetail -Message "Erstellt: $createdText"
    }
}

function Get-GovernanceRelationshipTemplateStatus {
    <#
    .SYNOPSIS
    Leitet aus einem Beziehungsinventarobjekt die kurze Template-Einstufung und einen etwaigen Hinweisgrund für die Anzeige ab.

    .DESCRIPTION
    Diese reine Darstellungsfunktion übersetzt die bereits vorhandenen Felder TemplateExists, TemplateManagementState und
    IsSystemRelationship in eine kurze Bezeichnung (Managed, Untracked, System, Malformed, Unknown, Nicht im Inventar oder
    Nicht verfügbar) und, für auffällige Zustände, in einen deutschen Hinweisgrund mit der Template-ID. Sie klassifiziert
    keine Beziehungen neu, ruft Microsoft Graph nicht auf und verändert das Inventarobjekt nicht. Ein fehlendes Template ist
    nur belastbar, solange das Template-Inventar vollständig gelesen wurde; sonst weist der Grund darauf hin.

    .PARAMETER Item
    Das normalisierte Inventarobjekt aus ConvertTo-GovernanceRelationshipInventoryObject.

    .PARAMETER TemplateInventoryComplete
    Gibt an, ob das Template-Inventar vollständig gelesen wurde.

    .OUTPUTS
    PSCustomObject mit Label und Reason. Reason ist leer, wenn kein Hinweis nötig ist.

    .NOTES
    Der Hinweisgrund nennt die Prüfung in Option [4] und stellt keine Orphan-Bewertung dar.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [bool] $TemplateInventoryComplete = $true
    )

    $templateExists = Get-SafeProperty -InputObject $Item -Name 'TemplateExists'
    $templateState = [string] (Get-SafeProperty -InputObject $Item -Name 'TemplateManagementState')
    $isSystem = [bool] (Get-SafeProperty -InputObject $Item -Name 'IsSystemRelationship' -Default $false)
    $policyId = [string] (Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateId')
    $idText = if ([string]::IsNullOrWhiteSpace($policyId)) { 'keine Template-ID im Snapshot' } else { $policyId }
    $label = ''
    $reason = ''

    if ($isSystem) {
        $label = 'System'
    }
    elseif ($null -eq $templateExists) {
        $label = 'Nicht verfügbar'
        $reason = "Template-Status nicht verfügbar | Template-ID: $idText"
    }
    elseif (-not [bool] $templateExists) {
        $label = 'Nicht im Inventar'
        $reason = if ($TemplateInventoryComplete) {
            "Template nicht im Master-Template-Inventar, mögliche verwaiste Beziehung (Prüfung in Option [4]) | Template-ID: $idText"
        }
        else {
            "Template nicht im unvollständig gelesenen Template-Inventar, daher nicht belastbar | Template-ID: $idText"
        }
    }
    else {
        switch ($templateState) {
            'ManagedTemplate' { $label = 'Managed' }
            'DefaultTemplate' { $label = 'System' }
            'UntrackedTemplate' {
                $label = 'Untracked'
                $reason = "Template außerhalb der Namenskonvention, nicht nachverfolgt | Template-ID: $idText"
            }
            'MalformedManagedTemplate' {
                $label = 'Malformed'
                $reason = "Verwaltetes Template mit fehlerhaften Daten | Template-ID: $idText"
            }
            'UnknownTemplateData' {
                $label = 'Unknown'
                $reason = "Template mit unlesbaren Daten | Template-ID: $idText"
            }
            default { $label = if ([string]::IsNullOrWhiteSpace($templateState)) { 'Unbekannt' } else { $templateState } }
        }
    }

    return [pscustomobject]@{ Label = $label; Reason = $reason }
}

function Format-GovernanceOriginalMetadata {
    <#
    .SYNOPSIS
    Fasst die ursprünglichen Graph-Metadaten einer Beziehung für die Diagnoseanzeige in einer Zeile zusammen.

    .DESCRIPTION
    Diese reine Darstellungsfunktion listet die obersten Eigenschaften des unveränderten Graph-Objekts als Name=Wert auf.
    Der policySnapshot erscheint verdichtet mit policyId, Version und der Anzahl der Rollen- und Anwendungszuweisungen;
    weitere verschachtelte Werte erscheinen als kompaktes JSON. Bereits an anderer Stelle der Diagnoseansicht gezeigte
    Felder lassen sich über ExcludeName auslassen, sodass unbekannte oder zukünftige Graph-Eigenschaften sichtbar
    bleiben. Sie ruft Microsoft Graph nicht auf und verändert das Originalobjekt nicht.

    .PARAMETER InputObject
    Das Originalobjekt aus der Eigenschaft OriginalObject des Inventarobjekts. Darf $null sein.

    .PARAMETER ExcludeName
    Optionale Eigenschaftsnamen, die nicht erneut aufgelistet werden, weil die Diagnoseansicht sie bereits zeigt.

    .OUTPUTS
    System.String. Die kompakte Zusammenfassung oder nicht verfügbar.

    .NOTES
    Das vollständige Originalobjekt bleibt unverändert in OriginalObject des strukturierten Ergebnisses.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [string[]] $ExcludeName = @()
    )

    if ($null -eq $InputObject) {
        return 'nicht verfügbar'
    }

    $entries = if ($InputObject -is [System.Collections.IDictionary]) {
        @($InputObject.Keys | ForEach-Object { [pscustomobject]@{ Name = [string] $_; Value = $InputObject[$_] } })
    }
    else {
        @($InputObject.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Name = [string] $_.Name; Value = $_.Value } })
    }

    $parts = [System.Collections.Generic.List[string]]::new()

    foreach ($entry in @($entries | Where-Object { $_.Name -notin $ExcludeName })) {
        $value = $entry.Value

        if ($entry.Name -eq 'policySnapshot') {
            $roleCount = @(Get-SafeArray -InputObject $value -Name 'delegatedAdministrationRoleAssignments').Count
            $applicationCount = @(Get-SafeArray -InputObject $value -Name 'multiTenantApplicationsToProvision').Count
            $parts.Add(
                "policySnapshot(policyId=$([string] (Get-SafeProperty -InputObject $value -Name 'policyId')), " +
                "version=$([string] (Get-SafeProperty -InputObject $value -Name 'version')), " +
                "Rollenzuweisungen=$roleCount, Anwendungszuweisungen=$applicationCount)"
            )
        }
        elseif ($null -eq $value -or $value -is [string] -or $value -is [ValueType]) {
            $parts.Add("$($entry.Name)=$value")
        }
        else {
            $parts.Add("$($entry.Name)=$(($value | ConvertTo-Json -Depth 3 -Compress))")
        }
    }

    return ($parts -join ', ')
}

function Write-GovernanceRelationshipInventory {
    <#
    .SYNOPSIS
    Rendert das normalisierte finale Beziehungsinventar kompakt für einen, konfigurierte oder alle Tenants im Master.

    .DESCRIPTION
    Diese rein lesende Präsentationsfunktion gehört ausschließlich zum aktivierten sichtbaren Menüpunkt [3]. Sie zeigt
    normalisierte Inventarobjekte aus Get-GovernanceRelationship.ps1 zuerst für konfigurierte Member in
    Konfigurationsreihenfolge, danach mehrdeutig konfigurierte Member und zuletzt alle nicht konfigurierten Tenants unter
    NICHT KONFIGURIERTE TENANTS, sortiert nach governedTenantName und Tenant-ID. Die Identität eines Members (Name, FQDN,
    Tenant-ID und Konfigurationsstatus) erscheint genau einmal je Member; die Beziehungen darunter zeigen nur Template,
    Version, Status, Template-Einstufung und die vollständige Beziehungs-ID. Bei auffälligen Zuständen (Template nicht im
    Inventar, nicht nachverfolgt, fehlerhaft, unbekannt, mehrdeutige Konfiguration) steht der Grund mit den stabilen IDs
    auch ohne -Diagnostic in der Anzeige. Alle weiteren Metadaten (Template-ID, Tenant-IDs, createdType, Erstellzeit,
    Systembeziehung, Graph-Rohdaten) erscheinen nur mit -Diagnostic. Beziehungen innerhalb eines Tenants sind
    deterministisch sortiert. Gezeigte Zeilen und Zähler werden aus denselben Gruppierungen gebildet und stimmen daher
    immer überein. Nicht auflösbare konfigurierte Member, mehrdeutige Konfigurationen und unvollständige Inventare
    erscheinen als Diagnose. Die Funktion liest keine zusätzlichen Graph-Ressourcen, verändert keine Rückgabeobjekte und
    klassifiziert keine Beziehungen.

    .PARAMETER Member
    Geordnete konfigurierte Member-Metadaten für die Gruppierung.

    .PARAMETER SelectedMember
    Optional genau ein ausgewähltes Member-Metadatenobjekt für die Einzel-Member-Ansicht.

    .PARAMETER RelationshipStatus
    Wirksamer Statusfilter Active, Terminated oder All.

    .PARAMETER Relationship
    Normalisierte Inventarobjekte aus ConvertTo-GovernanceRelationshipInventoryObject.

    .PARAMETER Inventory
    Optionales gemeinsames Live-Inventar für Vollständigkeitsdiagnosen.

    .PARAMETER UnresolvedMembers
    Konfigurierte Member, deren Tenant-ID nicht aufgelöst werden konnte.

    .PARAMETER AmbiguousMembers
    Mehrdeutige Member-Konfigurationen.

    .PARAMETER Scope
    Wirksamer Beziehungsumfang AllInMaster, ConfiguredMembers oder OneMember.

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
        [object[]] $Relationship = @(),

        [AllowNull()]
        [object] $Inventory = $null,

        [AllowEmptyCollection()]
        [object[]] $UnresolvedMembers = @(),

        [AllowEmptyCollection()]
        [object[]] $AmbiguousMembers = @(),

        [ValidateSet('AllInMaster', 'ConfiguredMembers', 'OneMember')]
        [string] $Scope = 'AllInMaster'
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $members = @($Member | Where-Object { $null -ne $_ })
    $items = @($Relationship | Where-Object { $null -ne $_ })
    $statusText = switch ($RelationshipStatus) {
        'Active' { 'Aktiv' }
        'Terminated' { 'Beendet' }
        'All' { 'Alle' }
    }
    $scopeText = switch ($Scope) {
        'AllInMaster' { 'Alle Beziehungen im Master' }
        'ConfiguredMembers' { 'Nur Beziehungen konfigurierter Member' }
        'OneMember' { 'Ein konfigurierter Member' }
    }
    $countLabel = switch ($RelationshipStatus) {
        'Active' { 'Aktive Beziehungen' }
        'Terminated' { 'Beendete Beziehungen' }
        'All' { 'Beziehungen' }
    }
    $templateInventoryComplete = $true
    $inventoryDiagnostics = [System.Collections.Generic.List[string]]::new()

    $unresolvedSuffix = switch ($Scope) {
        'AllInMaster' { ' Sie erscheinen unter NICHT KONFIGURIERTE TENANTS.' }
        'ConfiguredMembers' { ' In diesem Umfang werden sie nicht angezeigt.' }
        default { '' }
    }

    foreach ($unresolved in @($UnresolvedMembers | Where-Object { $null -ne $_ })) {
        $inventoryDiagnostics.Add(
            "Nicht aufgelöster konfigurierter Member: $([string] (Get-SafeProperty -InputObject $unresolved -Name 'MemberName')) | " +
            "$([string] (Get-SafeProperty -InputObject $unresolved -Name 'MemberTenantFqdn')) - die Tenant-ID fehlt, daher " +
            "können seine Beziehungen nicht zugeordnet werden.$unresolvedSuffix"
        )
    }

    $ambiguousReasonByFqdn = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($ambiguous in @($AmbiguousMembers | Where-Object { $null -ne $_ })) {
        $ambiguousFqdn = [string] (Get-SafeProperty -InputObject $ambiguous -Name 'MemberTenantFqdn')
        $ambiguousError = [string] (Get-SafeProperty -InputObject $ambiguous -Name 'ConfigurationError')
        $inventoryDiagnostics.Add("Mehrdeutige Member-Konfiguration: $ambiguousFqdn | $ambiguousError")

        if (-not [string]::IsNullOrWhiteSpace($ambiguousFqdn)) {
            $ambiguousReasonByFqdn[$ambiguousFqdn] = $ambiguousError
        }
    }

    if ($null -ne $Inventory) {
        if (-not [bool] (Get-SafeProperty -InputObject $Inventory -Name 'TemplateInventoryComplete' -Default $true)) {
            $templateInventoryComplete = $false
            $inventoryDiagnostics.Add(
                "Template-Inventar unvollständig: $([string] (Get-SafeProperty -InputObject $Inventory -Name 'TemplateInventoryIssue')) " +
                'Ein fehlendes Template ist dann nicht belastbar.'
            )
        }

        if (-not [bool] (Get-SafeProperty -InputObject $Inventory -Name 'RelationshipInventoryComplete' -Default $true)) {
            $inventoryDiagnostics.Add(
                [string] (Get-SafeProperty -InputObject $Inventory -Name 'RelationshipInventoryIssue')
            )
        }
    }

    # Jede Beziehung gehört genau einer Anzeigegruppe an; Zähler und gedruckte Zeilen entstehen aus denselben Listen.
    $configuredItems = [System.Collections.Generic.List[object]]::new()
    $ambiguousItems = [System.Collections.Generic.List[object]]::new()
    $unconfiguredItems = [System.Collections.Generic.List[object]]::new()
    $groupedItems = [System.Collections.Generic.List[object]]::new()

    $memberIndexByTenantId = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $memberIndexByFqdn = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)

    for ($memberIndex = 0; $memberIndex -lt $members.Count; $memberIndex++) {
        $groupedItems.Add([System.Collections.Generic.List[object]]::new())
        $indexedTenantId = [string] (Get-SafeProperty -InputObject $members[$memberIndex] -Name 'TenantId')
        $indexedFqdn = [string] (
            Get-SafeProperty -InputObject $members[$memberIndex] -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $members[$memberIndex] -Name 'TenantPrimaryDomain'
            )
        )

        if (-not [string]::IsNullOrWhiteSpace($indexedTenantId)) {
            $null = $memberIndexByTenantId.TryAdd($indexedTenantId, $memberIndex)
        }

        if (-not [string]::IsNullOrWhiteSpace($indexedFqdn)) {
            $null = $memberIndexByFqdn.TryAdd($indexedFqdn, $memberIndex)
        }
    }

    if ($null -ne $SelectedMember) {
        foreach ($relationshipItem in $items) {
            $configuredItems.Add($relationshipItem)
        }
    }
    else {
        foreach ($relationshipItem in $items) {
            $state = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'MemberConfigurationState')

            if ($state -eq 'Mehrdeutig') {
                $ambiguousItems.Add($relationshipItem)
                continue
            }

            if ($state -eq 'Nicht konfiguriert') {
                $unconfiguredItems.Add($relationshipItem)
                continue
            }

            $relationshipTenantId = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'GovernedTenantId')
            $relationshipFqdn = [string] (Get-SafeProperty -InputObject $relationshipItem -Name 'MemberTenantFqdn')
            $matchedIndex = -1
            $indexByTenantId = 0
            $indexByFqdn = 0

            # Der erste konfigurierte Member, der über Tenant-ID oder FQDN passt, bestimmt die Gruppe.
            if ($memberIndexByTenantId.TryGetValue($relationshipTenantId, [ref] $indexByTenantId)) {
                $matchedIndex = $indexByTenantId
            }

            if ($memberIndexByFqdn.TryGetValue($relationshipFqdn, [ref] $indexByFqdn) -and ($matchedIndex -lt 0 -or $indexByFqdn -lt $matchedIndex)) {
                $matchedIndex = $indexByFqdn
            }

            if ($matchedIndex -ge 0) {
                $groupedItems[$matchedIndex].Add($relationshipItem)
                $configuredItems.Add($relationshipItem)
            }
            else {
                # Ohne passenden konfigurierten Member bleibt die Beziehung sichtbar und gilt als nicht konfiguriert.
                $unconfiguredItems.Add($relationshipItem)
            }
        }
    }

    # Kopf: Überschrift, Umfang und Filter in einer Zeile, danach alle Zähler gepackt.
    $title = 'GOVERNANCE-BEZIEHUNGEN'
    Write-Log -Message ''
    Write-Log -Message $title
    Write-Log -Message ('-' * $title.Length)
    Write-Log -Wrap -Message "Umfang: $scopeText | Filter: $statusText"

    $counterItems = [System.Collections.Generic.List[string]]::new()
    $counterItems.Add("Beziehungen: $($items.Count)")

    if ($null -eq $SelectedMember) {
        $counterItems.Add("Konfiguriert: $($configuredItems.Count)")
        $counterItems.Add("Nicht konfiguriert: $($unconfiguredItems.Count)")

        if ($ambiguousItems.Count -gt 0) {
            $counterItems.Add("Mehrdeutig: $($ambiguousItems.Count)")
        }
    }

    Write-GovernanceCounterLine -Item $counterItems.ToArray()
    Write-Log -OperationalDetail -Message "Konfigurierte Member in der Konfiguration: $($members.Count)"

    if ($inventoryDiagnostics.Count -gt 0) {
        Write-Log -Message ''
        Write-Log -Level WARN -Message 'DIAGNOSE'

        foreach ($diagnosticText in $inventoryDiagnostics) {
            Write-Log -Level WARN -Indent 1 -Wrap -Message ([string] $diagnosticText)
        }
    }

    $sortKey = @('PolicyTemplateDisplayName', 'PolicyTemplateVersion', 'RelationshipId')

    # Identität eines Members genau einmal: Name | FQDN, Tenant-ID und Konfigurationsstatus mit Beziehungsanzahl.
    $writeMemberHeading = {
        param(
            [Parameter(Mandatory)]
            [string] $Number,

            [Parameter(Mandatory)]
            [string] $Name,

            [string] $Fqdn,

            [string] $TenantId,

            [string] $StateText,

            [int] $ItemCount
        )

        $headingText = if ([string]::IsNullOrWhiteSpace($Fqdn) -or [string]::Equals($Name, $Fqdn, $comparison)) {
            "[$Number] $Name"
        }
        else {
            "[$Number] $Name | $Fqdn"
        }
        $tenantText = if ([string]::IsNullOrWhiteSpace($TenantId)) { 'nicht aufgelöst' } else { $TenantId }

        Write-Log -Message ''
        Write-Log -Wrap -Message $headingText
        Write-Log -Message "    Tenant-ID: $tenantText"
        Write-Log -Wrap -WrapIndent 4 -Message "    Status: $StateText | ${countLabel}: $ItemCount"
    }

    # Eine Beziehung als Zeile mit Template, Version, Status und Einstufung; die vollständige ID folgt darunter.
    $writeItem = {
        param(
            [Parameter(Mandatory)]
            [object] $Item,

            [Parameter(Mandatory)]
            [string] $Number
        )

        $templateName = [string] (
            Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateDisplayName' -Default (
                Get-SafeProperty -InputObject $Item -Name 'DisplayName'
            )
        )
        $versionValue = Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateVersion'
        $versionText = if ($null -eq $versionValue -or [string]::IsNullOrWhiteSpace([string] $versionValue)) {
            'Version unbekannt'
        }
        else {
            "v$versionValue"
        }
        $status = [string] (Get-SafeProperty -InputObject $Item -Name 'Status')
        $templateStatus = Get-GovernanceRelationshipTemplateStatus -Item $Item -TemplateInventoryComplete $templateInventoryComplete
        $detailPadding = ' ' * (4 + $Number.Length + 3)

        Write-Log -Wrap -WrapIndent ($Number.Length + 3) -Message "    [$Number] $templateName | $versionText | $status | $($templateStatus.Label)"
        Write-Log -Message "${detailPadding}ID: $([string] (Get-SafeProperty -InputObject $Item -Name 'RelationshipId'))"

        # Auffällige Zustände nennen Grund und stabile IDs auch ohne -Diagnostic.
        if (-not [string]::IsNullOrWhiteSpace([string] $templateStatus.Reason)) {
            Write-Log -Wrap -WrapIndent 7 -Message "${detailPadding}Grund: $($templateStatus.Reason)"
        }

        # Weitere Metadaten erscheinen nur mit -Diagnostic und stehen stets in der Logdatei.
        $templateState = [string] (Get-SafeProperty -InputObject $Item -Name 'TemplateManagementState')
        $templateExists = Get-SafeProperty -InputObject $Item -Name 'TemplateExists'
        $templateStateText = if ($null -eq $templateExists) {
            'Nicht verfügbar'
        }
        elseif ([bool] $templateExists) {
            "$(Get-GovernanceTemplateStateLabel -State $templateState) ($templateState)"
        }
        else {
            'Nicht im Template-Inventar'
        }
        $created = Get-SafeProperty -InputObject $Item -Name 'CreatedDateTime'
        $createdText = if ($null -ne $created) {
            '{0:dd.MM.yyyy HH:mm} Uhr' -f ([DateTime] $created).ToLocalTime()
        }
        else {
            'Nicht verfügbar'
        }
        $systemText = if ([bool] (Get-SafeProperty -InputObject $Item -Name 'IsSystemRelationship' -Default $false)) { 'Ja' } else { 'Nein' }

        Write-Log -OperationalDetail -Message "${detailPadding}Template-ID: $([string] (Get-SafeProperty -InputObject $Item -Name 'PolicyTemplateId'))"
        Write-Log -OperationalDetail -Wrap -WrapIndent 4 -Message "${detailPadding}Template-Status: $templateStateText | Systembeziehung: $systemText"
        Write-Log -OperationalDetail -Message "${detailPadding}Governed-Tenant-ID: $([string] (Get-SafeProperty -InputObject $Item -Name 'GovernedTenantId'))"
        Write-Log -OperationalDetail -Message "${detailPadding}Governing-Tenant-ID: $([string] (Get-SafeProperty -InputObject $Item -Name 'GoverningTenantId'))"
        Write-Log -OperationalDetail -Wrap -WrapIndent 4 -Message (
            "${detailPadding}Tenant-Name: $([string] (Get-SafeProperty -InputObject $Item -Name 'GovernedTenantName')) | " +
            "Konfiguration: $([string] (Get-SafeProperty -InputObject $Item -Name 'MemberConfigurationState'))"
        )
        Write-Log -OperationalDetail -Wrap -WrapIndent 4 -Message (
            "${detailPadding}CreatedType: $([string] (Get-SafeProperty -InputObject $Item -Name 'CreatedType')) | Erstellt: $createdText"
        )
        $shownGraphField = @('id', 'governingTenantId', 'governedTenantId', 'governedTenantName', 'status', 'createdType', 'creationDateTime')
        $graphSummary = Format-GovernanceOriginalMetadata -InputObject (Get-SafeProperty -InputObject $Item -Name 'OriginalObject') -ExcludeName $shownGraphField
        Write-Log -OperationalDetail -Wrap -WrapIndent 4 -Message "${detailPadding}Graph (weitere Felder): $graphSummary"
    }

    if ($items.Count -eq 0) {
        # Auch ohne Beziehungen bleibt die Identität des ausgewählten Members sichtbar.
        if ($null -ne $SelectedMember) {
            $emptyName = [string] (
                Get-SafeProperty -InputObject $SelectedMember -Name 'MemberName' -Default (
                    Get-SafeProperty -InputObject $SelectedMember -Name 'MemberTenantFqdn'
                )
            )
            $emptyFqdn = [string] (
                Get-SafeProperty -InputObject $SelectedMember -Name 'MemberTenantFqdn' -Default (
                    Get-SafeProperty -InputObject $SelectedMember -Name 'TenantPrimaryDomain'
                )
            )
            & $writeMemberHeading -Number '1' -Name $emptyName -Fqdn $emptyFqdn -TenantId ([string] (Get-SafeProperty -InputObject $SelectedMember -Name 'TenantId')) -StateText 'Konfiguriert' -ItemCount 0
        }

        Write-Log -Message ''

        if ($null -ne $SelectedMember) {
            Write-Log -Message 'Für diesen Member entsprechen keine Governance-Beziehungen dem ausgewählten Filter.'
        }
        else {
            Write-Log -Message 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        }

        return
    }

    # Einzel-Member-Ansicht: ein Member-Block mit deterministisch sortierten Beziehungen.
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
        $ordered = @($items | Sort-Object -Property $sortKey)
        $relationshipMemberName = [string] (Get-SafeProperty -InputObject $ordered[0] -Name 'MemberName')

        if (
            [string]::IsNullOrWhiteSpace($selectedName) -or
            [string]::Equals($selectedName, $selectedFqdn, $comparison)
        ) {
            if (-not [string]::IsNullOrWhiteSpace($relationshipMemberName)) {
                $selectedName = $relationshipMemberName
            }
        }

        $writeParameters = @{
            Number    = '1'
            Name      = $selectedName
            Fqdn      = $selectedFqdn
            TenantId  = $selectedTenantId
            StateText = 'Konfiguriert'
            ItemCount = $ordered.Count
        }
        & $writeMemberHeading @writeParameters
        Write-Log -Message ''

        for ($index = 0; $index -lt $ordered.Count; $index++) {
            & $writeItem -Item $ordered[$index] -Number ("1.$($index + 1)")
        }

        return
    }

    $memberPosition = 0

    for ($memberIndex = 0; $memberIndex -lt $members.Count; $memberIndex++) {
        $memberEntry = $members[$memberIndex]
        $memberFqdn = [string] (
            Get-SafeProperty -InputObject $memberEntry -Name 'MemberTenantFqdn' -Default (
                Get-SafeProperty -InputObject $memberEntry -Name 'TenantPrimaryDomain'
            )
        )
        $memberItems = @($groupedItems[$memberIndex] | Sort-Object -Property $sortKey)

        if ($memberItems.Count -eq 0) {
            continue
        }

        $memberPosition++
        $memberName = [string] (Get-SafeProperty -InputObject $memberEntry -Name 'MemberName' -Default $memberFqdn)
        $relationshipMemberName = [string] (Get-SafeProperty -InputObject $memberItems[0] -Name 'MemberName')

        if (
            ([string]::IsNullOrWhiteSpace($memberName) -or [string]::Equals($memberName, $memberFqdn, $comparison)) -and
            -not [string]::IsNullOrWhiteSpace($relationshipMemberName)
        ) {
            $memberName = $relationshipMemberName
        }

        $memberTenantId = [string] (Get-SafeProperty -InputObject $memberEntry -Name 'TenantId')

        if ([string]::IsNullOrWhiteSpace($memberTenantId)) {
            $memberTenantId = [string] (Get-SafeProperty -InputObject $memberItems[0] -Name 'GovernedTenantId')
        }

        $writeParameters = @{
            Number    = [string] $memberPosition
            Name      = $memberName
            Fqdn      = $memberFqdn
            TenantId  = $memberTenantId
            StateText = 'Konfiguriert'
            ItemCount = $memberItems.Count
        }
        & $writeMemberHeading @writeParameters
        Write-Log -Message ''

        for ($relationshipIndex = 0; $relationshipIndex -lt $memberItems.Count; $relationshipIndex++) {
            & $writeItem -Item $memberItems[$relationshipIndex] -Number ("$memberPosition.$($relationshipIndex + 1)")
        }
    }

    # Mehrdeutige und nicht konfigurierte Tenants erscheinen je Tenant gruppiert in eigenen Abschnitten.
    $writeTenantSection = {
        param(
            [Parameter(Mandatory)]
            [string] $SectionTitle,

            [Parameter(Mandatory)]
            [object[]] $SectionItem,

            [Parameter(Mandatory)]
            [bool] $ShowMember
        )

        $tenantGroups = @(
            $SectionItem |
                Group-Object -Property GovernedTenantId |
                Sort-Object -Property @(
                    @{ Expression = { [string] $_.Group[0].GovernedTenantName } }
                    @{ Expression = { [string] $_.Name } }
                )
        )

        Write-Log -Message ''
        Write-Log -Message $SectionTitle
        Write-Log -Message ('-' * $SectionTitle.Length)
        Write-GovernanceCounterLine -Item @("Tenants: $($tenantGroups.Count)", "Beziehungen: $($SectionItem.Count)")

        for ($tenantIndex = 0; $tenantIndex -lt $tenantGroups.Count; $tenantIndex++) {
            $tenantItems = @($tenantGroups[$tenantIndex].Group | Sort-Object -Property $sortKey)
            $tenantName = [string] (Get-SafeProperty -InputObject $tenantItems[0] -Name 'GovernedTenantName')
            $tenantId = [string] $tenantGroups[$tenantIndex].Name
            $tenantNumber = $tenantIndex + 1
            $heading = if ($ShowMember) {
                "[$tenantNumber] $([string] (Get-SafeProperty -InputObject $tenantItems[0] -Name 'MemberName')) | " +
                "$([string] (Get-SafeProperty -InputObject $tenantItems[0] -Name 'MemberTenantFqdn')) | $tenantId"
            }
            elseif ([string]::IsNullOrWhiteSpace($tenantName)) {
                "[$tenantNumber] $tenantId"
            }
            else {
                "[$tenantNumber] $tenantName | $tenantId"
            }

            Write-Log -Message ''
            Write-Log -Wrap -Message $heading

            # Bei mehrdeutiger Konfiguration steht der Grund direkt am Tenant, nicht nur im Diagnoseblock.
            if ($ShowMember) {
                $ambiguousFqdnForTenant = [string] (Get-SafeProperty -InputObject $tenantItems[0] -Name 'MemberTenantFqdn')
                $ambiguousReason = ''

                if ($ambiguousReasonByFqdn.TryGetValue($ambiguousFqdnForTenant, [ref] $ambiguousReason) -and -not [string]::IsNullOrWhiteSpace($ambiguousReason)) {
                    Write-Log -Wrap -WrapIndent 7 -Message "    Grund: $ambiguousReason"
                }
            }

            for ($relationshipIndex = 0; $relationshipIndex -lt $tenantItems.Count; $relationshipIndex++) {
                & $writeItem -Item $tenantItems[$relationshipIndex] -Number ("$tenantNumber.$($relationshipIndex + 1)")
            }
        }
    }

    if ($ambiguousItems.Count -gt 0) {
        & $writeTenantSection -SectionTitle 'MEHRDEUTIGE KONFIGURATION' -SectionItem $ambiguousItems.ToArray() -ShowMember $true
    }

    if ($unconfiguredItems.Count -gt 0) {
        & $writeTenantSection -SectionTitle 'NICHT KONFIGURIERTE TENANTS' -SectionItem $unconfiguredItems.ToArray() -ShowMember $false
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
    $planCounters = @(
        foreach ($summaryEntry in @(
                @{ Label = 'Ausgewählte Member:'; Value = $planOverview.SelectedMembers }
                @{ Label = 'Member mit Kandidaten:'; Value = $planOverview.MembersWithCandidates }
                @{ Label = 'Kandidaten insgesamt:'; Value = $planOverview.CandidatesTotal }
                @{ Label = 'Orphan:'; Value = $planOverview.Orphan }
                @{ Label = 'Empty:'; Value = $planOverview.Empty }
                @{ Label = 'Blockierte Elemente:'; Value = $planOverview.BlockedItems }
                @{ Label = 'Ausgeschlossene Elemente:'; Value = $planOverview.ExcludedItems }
            )) {
            "$($summaryEntry.Label) $($summaryEntry.Value)"
        }
    )
    Write-GovernanceCounterLine -Item $planCounters

    if ([int] $planOverview.FailedMembers -gt 0) {
        Write-Log -Level WARN -Wrap -Message "Fehlgeschlagene Member: $($planOverview.FailedMembers)"
    }

    $memberNumber = 0

    foreach ($planRow in @($planOverview.MemberRows)) {
        $rowItemCount = [int] $planRow.CandidateCount + [int] $planRow.BlockedCount + [int] $planRow.ExcludedCount

        if ($rowItemCount -eq 0 -and -not [bool] $planRow.Failed) {
            continue
        }

        $memberNumber++
        Write-Log -Message ''
        Write-Log -Wrap -Message "[$memberNumber] $(Format-GovernanceMemberIdentity -Identity $planRow)"

        if ([bool] $planRow.Failed) {
            Write-Log -Level ERROR -Indent 2 -Wrap -Message "Fehler: $($planRow.Error)"
        }

        if ($rowItemCount -eq 0) {
            continue
        }

        Write-GovernanceCounterLine -Indent 2 -Item @(
            "Orphan: $($planRow.Orphan)"
            "Empty: $($planRow.Empty)"
            "Blockiert: $($planRow.BlockedCount)"
            "Ausgeschlossen: $($planRow.ExcludedCount)"
        )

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

            Write-Log -Indent 2 -Wrap -Message "$marker $itemTitle"

            foreach ($detailLine in $detailLines) {
                Write-Log -Indent 2 -Wrap -WrapIndent 17 -Message ($detailPrefix + $detailLine)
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
    Write-Log -Wrap -Message (
        "Hinweis: [F] beendet keine Beziehung. Es folgen Member-Anmeldung, erneute Prüfung und für jeden der " +
        "$candidateCount Kandidaten eine eigene getippte Bestätigung."
    )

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

    foreach ($line in $lines) {
        Write-Log -Wrap -WrapIndent 18 -Message $line
    }

    $warningLines = if ([string] $Item.CandidateType -eq 'Orphan') {
        @(
            'VERWAISTE BEZIEHUNG'
            '-------------------'
            'Das Governance Policy Template existiert im Master nicht mehr.'
            'Die aktive Beziehung kann über ihren gespeicherten Policy-Snapshot weiterhin'
            'Rollen oder Anwendungen im Member-Tenant bereitstellen.'
            'Die Beendigung entfernt diese aktive Governance-Beziehung.'
        )
    }
    else {
        @(
            'LEERE BEZIEHUNG'
            '---------------'
            'Das aktuelle Governance Policy Template enthält keine Rollen- oder'
            'Anwendungszuweisungen.'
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
            "Member: $(Format-GovernanceMemberIdentity -Identity $Item)"
            "Kandidat: $([string] $Item.CandidateType)"
            "Beziehung-ID: $relationshipId"
            'Zum Beenden die ersten 8 Zeichen der Beziehung-ID eingeben:'
            '[A] Kandidat ablehnen | [S] Gesamten Bereinigungslauf anhalten | [?] Hilfe'
        )) {
        Write-GovernanceMenuLine -Text $line -Wrap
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
            '[1] Alle Member mit Bereinigungskandidaten'
            '[2] Einen bestimmten Member auswählen'
            '[H] Zurück zum Hauptmenü'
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

    foreach ($line in @('', $heading, ('-' * $heading.Length))) {
        Write-Log -Message $line -ConsoleLine @(New-ConsoleSegment -Text $line)
    }

    for ($rowIndex = 0; $rowIndex -lt $rows.Count; $rowIndex++) {
        $row = $rows[$rowIndex]
        $rowText = "[$($rowIndex + 1)] $(Format-GovernanceMemberIdentity -Identity $row) | Orphan: $($row.Orphan) | Empty: $($row.Empty)"

        if ([int] $row.BlockedCount -gt 0) {
            $rowText += " | Blockiert: $($row.BlockedCount)"
        }

        Write-GovernanceMenuLine -Text $rowText -Wrap
    }

    Write-GovernanceMenuLine -Text '[H] Zurück'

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

    # Member- und Kandidatenzähler stehen gepackt in wenigen Zeilen; Bezeichnungen und Werte bleiben unverändert.
    $memberCounters = [System.Collections.Generic.List[string]]::new()

    foreach ($memberEntry in @(
            @{ Label = 'Verarbeitete Member:'; Value = $overview.ProcessedMembers }
            @{ Label = 'Member bereinigt:'; Value = $overview.CleanedMembers }
            @{ Label = 'Teilweise bereinigt:'; Value = $overview.PartiallyCleanedMembers }
            @{ Label = 'Ohne Kandidaten:'; Value = $overview.MembersWithoutCandidates }
            @{ Label = 'Abgelehnt:'; Value = $overview.DeclinedMembers }
            @{ Label = 'Blockiert:'; Value = $overview.BlockedMembers }
            @{ Label = 'Fehlgeschlagen:'; Value = $overview.FailedMembers }
        )) {
        $memberCounters.Add("$($memberEntry.Label) $($memberEntry.Value)")
    }

    foreach ($optionalMemberEntry in @(
            @{ Label = 'Angehalten:'; Value = [int] $overview.StoppedMembers }
            @{ Label = 'Nur geplant (WhatIf):'; Value = [int] $overview.WhatIfMembers }
            @{ Label = 'Bestätigung nötig:'; Value = [int] $overview.ConfirmationRequiredMembers }
        )) {
        if ($optionalMemberEntry.Value -gt 0) {
            $memberCounters.Add("$($optionalMemberEntry.Label) $($optionalMemberEntry.Value)")
        }
    }

    Write-GovernanceCounterLine -Item $memberCounters.ToArray()
    $candidateCounters = [System.Collections.Generic.List[string]]::new()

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
        $candidateCounters.Add("$($candidateEntry.Label) $($candidateEntry.Value)")
    }

    foreach ($optionalCandidateEntry in @(
            @{ Label = 'WhatIf:'; Value = [int] $overview.WhatIf }
            @{ Label = 'Bestätigung nötig:'; Value = [int] $overview.ConfirmationRequired }
        )) {
        if ($optionalCandidateEntry.Value -gt 0) {
            $candidateCounters.Add("$($optionalCandidateEntry.Label) $($optionalCandidateEntry.Value)")
        }
    }

    Write-GovernanceCounterLine -Item $candidateCounters.ToArray()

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
            Write-Log -Wrap -Message (Format-GovernanceMemberIdentity -Identity $sectionItem)
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Typ:' $typeText 15)
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Beziehung-ID:' $sectionItem.RelationshipId 15)
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Template-ID:' $sectionItem.PolicyTemplateId 15)
            Write-Log -Indent 2 -Wrap -Message (& $formatLine 'Ergebnis:' $outcomeText 15)
            Write-Log -Indent 2 -Wrap -WrapIndent 15 -Message (& $formatLine 'Grund:' $reasonText 15)

            if (-not [string]::IsNullOrWhiteSpace([string] $sectionItem.PatchClientRequestId)) {
                $correlationText = "client-request-id $($sectionItem.PatchClientRequestId)"

                if (-not [string]::IsNullOrWhiteSpace([string] $sectionItem.PatchRequestId)) {
                    $correlationText += ", request-id $($sectionItem.PatchRequestId)"
                }

                Write-Log -Indent 2 -Wrap -WrapIndent 15 -Message (& $formatLine 'Korrelation:' $correlationText 15)
            }
        }
    }
}
