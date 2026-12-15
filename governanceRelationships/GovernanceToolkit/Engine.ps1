#Requires -Version 7.6

<#
.SYNOPSIS
    Prüfung, Laden, Lebenszyklussteuerung der AzureApiEngine sowie zentraler Microsoft-Graph-HTTP-Transport.

.DESCRIPTION
    Dieses Modul kapselt das Laden und Prüfen des bereitgestellten AzureApiEngine-Moduls, das Starten und Stoppen der
    Engine-Instanz im Arbeitsspeicher, die öffentliche Auflösung von Tenant-IDs (Resolve-GovernanceTenantId) sowie die
    einzige Stelle für Microsoft-Graph-Anfragen im gesamten Toolkit (Invoke-MgGraphRequest und Get-GraphCollection). Alle Tokens
    verbleiben im Speicher der Engine; jede Graph-Operation gegen Master001 oder einen Member-Tenant läuft ausschließlich
    innerhalb einer aktiven Use-GovernanceSession über Invoke-MgGraphRequest.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Stammverzeichnis von governanceRelationships oberhalb des Unterordners GovernanceToolkit für den Standard-Modulpfad.
$script:GovernanceRoot = Split-Path -Path $PSScriptRoot -Parent

# Zwischenspeicher für Direktläufe ohne Toolkit-Kontext; eine gestartete Toolkit-Sitzung führt ihren Cache am Sitzungskontext.
# Fehlgeschlagene Auflösungen gelten nur für den laufenden Fachlauf, damit ein späterer Menüschritt sie erneut versuchen kann.
$script:GovernanceTenantIdResolutionCache = [System.Collections.Generic.Dictionary[string, object]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)
$script:GovernanceTenantIdFailureCache = [System.Collections.Generic.Dictionary[string, bool]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

# ---------------------------------------------------------------------------
# Modulprüfung, Cmdlet-Bindung und Lebenszyklus der AzureApiEngine
# ---------------------------------------------------------------------------

function Get-EngineMissingMessage {
    <#
    .SYNOPSIS
    Erstellt den vollständigen Hinweistext, wenn der Modulordner oder eine Pflichtdatei der AzureApiEngine fehlt.

    .DESCRIPTION
    Diese Hilfsfunktion formuliert bei fehlendem oder unvollständigem Engine-Verzeichnis die einheitliche deutsche
    Fehlermeldung mit Bezugsquelle, erforderlichen Dateien, Standardordner und Freigabehinweis (Unblock-File). Sie wird
    von Import-GovernanceEngine vor jeder Anmeldung an Master001 oder einem Member-Tenant aufgerufen, führt keinen
    Netzwerk- oder Microsoft-Graph-Aufruf aus und verändert keinen Zustand.

    .PARAMETER Problem
    Die konkrete Ursache (nicht vorhandener Ordner oder Name der fehlenden Datei).

    .OUTPUTS
    System.String. Die vollständige Fehlermeldung für den Operator.

    .NOTES
    Das Toolkit kompiliert oder lädt niemals Dateien aus externen Quellen nach.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Problem
    )

    # Standardablageort neben den Operator-Skripten im Verzeichnis governanceRelationships bestimmen.
    $defaultFolder = Join-Path -Path $script:GovernanceRoot -ChildPath 'AzureApiEngine'

    return (
        "$Problem Das Skript baut oder lädt nichts herunter. Das gebaute Modul der AzureApiEngine stellt Lennart " +
        'bereit. Der Modulordner muss AzureApiEngine.psd1, AzureApiEngine.dll, Microsoft.Identity.Client.dll und ' +
        'Microsoft.IdentityModel.Abstractions.dll enthalten. ' +
        "Den Ordner nach '$defaultFolder' legen (Standard, neben dem Skript) oder mit -EngineModulePath angeben. " +
        'Heruntergeladene Dateien vorher mit Unblock-File freigeben.'
    )
}

function Import-GovernanceEngine {
    <#
    .SYNOPSIS
    Prüft alle Pflichtdateien der AzureApiEngine, importiert das Modulmanifest und registriert dessen Cmdlets.

    .DESCRIPTION
    Diese Initialisierungsfunktion lädt zu Beginn jedes Operator-Skripts das bereitgestellte AzureApiEngine-Modul aus
    dem angegebenen Ordner oder Manifestpfad, bevor eine Tenant-ID aufgelöst oder eine Anmeldung an Master001 bzw.
    einem Member-Tenant geöffnet wird. Sie arbeitet rein lokal ohne Microsoft-Graph-Aufruf und verändert keinen
    Tenant-Zustand. Fehlt der Pfad, fehlt eine der vier Pflichtdateien oder stammt ein geladenes Modul von einem
    abweichenden Pfad, bricht sie sofort mit einer eindeutigen Fehlermeldung ab.

    .PARAMETER Path
    Pfad zum Modulordner der AzureApiEngine oder direkt zur Datei AzureApiEngine.psd1.

    .OUTPUTS
    Kein Rückgabewert. Hinterlegt das geprüfte PSModuleInfo und seine exportierten Cmdlets in Skriptvariablen.

    .NOTES
    Bindet im Produktivbetrieb exakt die Cmdlets des geladenen Moduls, damit globale Funktionen sie nicht überdecken können.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    # Zielpfad auflösen und sicherstellen, dass Ordner und sämtliche Pflichtdateien vor dem Import vorhanden sind.
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

    if (-not (Test-Path -LiteralPath $fullPath)) {
        throw (Get-EngineMissingMessage -Problem "Der Pfad '$fullPath' des Engine-Moduls existiert nicht.")
    }

    $moduleDirectory = if (Test-Path -LiteralPath $fullPath -PathType Container) {
        $fullPath
    }
    else {
        Split-Path -Path $fullPath -Parent
    }

    foreach ($fileName in $script:EngineRequiredFiles) {
        $filePath = Join-Path -Path $moduleDirectory -ChildPath $fileName

        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
            $problem = "Die Datei '$fileName' fehlt im Modulordner '$moduleDirectory'."
            throw (Get-EngineMissingMessage -Problem $problem)
        }
    }

    # Modulmanifest importieren und vorherige Cmdlet-Registrierungen zurücksetzen.
    $manifestPath = Join-Path -Path $moduleDirectory -ChildPath 'AzureApiEngine.psd1'
    $moduleDirectoryPath = [System.IO.Path]::TrimEndingDirectorySeparator(
        [System.IO.Path]::GetFullPath($moduleDirectory)
    )
    $script:GovernanceEngineModule = $null
    $script:GovernanceEngineModuleDirectory = $moduleDirectoryPath
    $script:GovernanceEngineCommands = @{}
    $importedModules = @()

    try {
        $importedModules = @(Import-Module -Name $manifestPath -PassThru -ErrorAction Stop)
    }
    catch {
        $detail = Protect-SensitiveText -Value $_.Exception.Message
        throw (
            "Das Engine-Modul konnte aus '$manifestPath' nicht geladen werden: $detail " +
            'Bei heruntergeladenen Dateien zuerst Unblock-File auf den Modulordner anwenden. Die Engine setzt ' +
            'PowerShell 7.6 oder neuer voraus (net10.0).'
        )
    }

    # Prüfen, ob das echte Modul vom erwarteten Pfad geladen wurde (oder in Offline-Tests ein gemocktes Import-Module lief).
    $loadedModules = @(
        @(@($importedModules) + @(Get-Module -Name AzureApiEngine -ErrorAction SilentlyContinue)) |
            Where-Object { $_ -is [System.Management.Automation.PSModuleInfo] -and $_.Name -eq 'AzureApiEngine' }
    )
    $selectedModules = @(
        $loadedModules | Where-Object {
            $candidatePath = [System.IO.Path]::TrimEndingDirectorySeparator(
                [System.IO.Path]::GetFullPath([string] $_.ModuleBase)
            )
            [string]::Equals($candidatePath, $moduleDirectoryPath, [System.StringComparison]::OrdinalIgnoreCase)
        }
    )
    $selectedModule = $selectedModules | Select-Object -First 1

    if ($null -eq $selectedModule) {
        if ($loadedModules.Count -gt 0) {
            $locations = @(
                $loadedModules | ForEach-Object {
                    "'$($_.ModuleBase)' (Modulversion $($_.Version))"
                }
            ) -join ', '
            throw (
                "Das erwartete Engine-Modul aus '$manifestPath' wurde nicht geladen; gefunden wurde nur " +
                "$locations. Die Engine wird nicht erstellt."
            )
        }

        foreach ($commandName in $script:EngineRequiredCommands) {
            if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                throw "Das Engine-Modul '$manifestPath' stellt das Cmdlet '$commandName' nicht bereit."
            }
        }

        return
    }

    # Alle erforderlichen Engine-Cmdlets direkt aus den Exporten des verifizierten Moduls registrieren.
    $script:GovernanceEngineModule = $selectedModule

    foreach ($commandName in $script:EngineRequiredCommands) {
        $command = $selectedModule.ExportedCommands[$commandName]

        if ($null -eq $command) {
            throw "Das Engine-Modul '$manifestPath' stellt das Cmdlet '$commandName' nicht bereit."
        }

        Assert-GovernanceEngineCommand -Name $commandName -Command $command
        $script:GovernanceEngineCommands[$commandName] = $command
    }
}

function Assert-GovernanceEngineCommand {
    <#
    .SYNOPSIS
    Stellt sicher, dass ein aufzurufender Befehl exakt zum geprüften AzureApiEngine-Modul gehört.

    .DESCRIPTION
    Diese Sicherheitsprüfung schützt jeden Aufruf eines Engine-Cmdlets (für Master001 wie für Member-Tenants) davor,
    versehentlich eine fremde oder verwaiste Funktion anstelle des geladenen Binärmoduls auszuführen. Sie wird beim
    Import sowie vor jedem Engine-Aufruf verwendet, führt keinen Netzwerk- oder Microsoft-Graph-Aufruf aus und verändert
    keinen Zustand. Weicht Name, Befehlstyp oder Modulinstanz ab, löst sie eine Ausnahme aus.

    .PARAMETER Name
    Der erwartete Name des Engine-Cmdlets.

    .PARAMETER Command
    Das zu prüfende CommandInfo-Objekt. Darf im Offline-Testmodus $null sein, solange kein echtes Modul geladen ist.

    .OUTPUTS
    Kein Rückgabewert. Bricht bei Abweichung mit einer Ausnahme ab.

    .NOTES
    Im Offline-Testmodus ($script:GovernanceEngineModule -eq $null) sind ausschließlich Funktions-Stubs zulässig.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [AllowNull()]
        [System.Management.Automation.CommandInfo] $Command
    )

    if ($null -ne $Command -and $Command.Name -ne $Name) {
        throw "Der ausgewählte Befehl '$($Command.Name)' passt nicht zum erwarteten Engine-Cmdlet '$Name'."
    }

    if ($null -eq $script:GovernanceEngineModule) {
        return
    }

    # Referenzgleichheit gegen das in Import-GovernanceEngine registrierte PSModuleInfo erzwingen.
    $actualModule = if ($null -eq $Command) { $null } else { $Command.Module }
    $actualPath = if ($null -eq $actualModule) { '<kein Modul>' } else { [string] $actualModule.ModuleBase }
    $isExactModule = $null -ne $actualModule -and
        [object]::ReferenceEquals($actualModule, $script:GovernanceEngineModule)

    if (
        $null -eq $Command -or
        $Command.CommandType -ne [System.Management.Automation.CommandTypes]::Cmdlet -or
        $Command.ModuleName -ne 'AzureApiEngine' -or
        -not $isExactModule
    ) {
        throw (
            "Der ausgewählte Befehl '$Name' stammt nicht aus dem importierten AzureApiEngine-Modul " +
            "'$script:GovernanceEngineModuleDirectory', sondern aus '$actualPath'. Die Engine wird nicht erstellt."
        )
    }
}

function Get-GovernanceEngineCommand {
    <#
    .SYNOPSIS
    Liefert das registrierte CmdletInfo des geladenen AzureApiEngine-Moduls oder im Testbetrieb die Stub-Funktion.

    .DESCRIPTION
    Diese Auflösungsfunktion beschafft für New-GovernanceEngine, Invoke-GovernanceEngineCommand und Invoke-MgGraphRequest den
    eindeutigen Befehl für einen Engine-Vorgang gegen Master001 oder einen Member-Tenant. Sie arbeitet lokal im
    Arbeitsspeicher ohne Netzwerk- oder Microsoft-Graph-Aufruf und verändert keinen Zustand. Ist ein echtes
    AzureApiEngine-Modul im Prozess geladen, ohne über Import-GovernanceEngine registriert worden zu sein, verweigert
    sie die Ausführung.

    .PARAMETER Name
    Der Name eines der sieben freigegebenen AzureApiEngine-Cmdlets.

    .OUTPUTS
    System.Management.Automation.CommandInfo des verifizierten Cmdlets oder der Offline-Test-Funktion.

    .NOTES
    Verhindert Mischzustände zwischen echten Engine-Assemblies und nachgebliebenen Test-Stubs in derselben Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet(
            'New-AzureApiEngine',
            'Start-AzureApiEngine',
            'Stop-AzureApiEngine',
            'Remove-AzureApiEngine',
            'Connect-AzureApiEngine',
            'Invoke-AzureApiRequest',
            'Resolve-AzureTenantId'
        )]
        [string] $Name
    )

    # Produktivpfad: ausschließlich das beim Import geprüfte und gemerkte CmdletInfo liefern.
    if ($null -ne $script:GovernanceEngineModule) {
        if (-not $script:GovernanceEngineCommands.ContainsKey($Name)) {
            throw "Das geprüfte AzureApiEngine-Modul stellt das registrierte Cmdlet '$Name' nicht bereit."
        }

        $command = $script:GovernanceEngineCommands[$Name]
        Assert-GovernanceEngineCommand -Name $Name -Command $command
        return $command
    }

    # Schutz gegen ein geladenes, aber nicht registriertes Binärmodul in derselben PowerShell-Sitzung.
    $loadedModule = @(Get-Module -Name AzureApiEngine -ErrorAction SilentlyContinue)

    if ($loadedModule.Count -gt 0) {
        throw (
            'Ein AzureApiEngine-Modul ist bereits geladen, aber kein CommandInfo wurde durch ' +
            'Import-GovernanceEngine für diesen Lauf registriert. Die Engine wird nicht erstellt.'
        )
    }

    # Offline-Testpfad: registrierten Funktions-Stub auflösen.
    Get-Command -Name $Name -CommandType Function -ErrorAction Stop
}

function Invoke-GovernanceEngineCommand {
    <#
    .SYNOPSIS
    Führt ein verifiziertes Cmdlet der AzureApiEngine oder im Offline-Test den zugehörigen Funktions-Stub aus.

    .DESCRIPTION
    Diese Aufruffunktion kapselt die Ausführung aller Verwaltungs- und Anmelde-Cmdlets der AzureApiEngine (Starten,
    Stoppen, Freigeben, Tenant-Auflösung und Anmeldung an Master001 oder Member-Tenants). Im Produktivbetrieb ruft sie
    direkt das modulgebundene CommandInfo auf; im Offline-Testbetrieb den Funktionsnamen, damit Pester-Mocks greifen.
    Sie sendet selbst keine direkten Microsoft-Graph-Aufrufe.

    .PARAMETER Name
    Der Name des auszuführenden Engine-Cmdlets.

    .PARAMETER Parameters
    Hashtable mit den zu splattenden Parametern für das Engine-Cmdlet.

    .PARAMETER Command
    Optional bereits aufgelöstes CommandInfo-Objekt, um erneute Nachschlageoperationen zu vermeiden.

    .OUTPUTS
    System.Object. Das unmittelbare Rückgabeobjekt des aufgerufenen Engine-Cmdlets.

    .NOTES
    Prüft vor jedem Aufruf über Assert-GovernanceEngineCommand die Herkunft des Befehls.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet(
            'New-AzureApiEngine',
            'Start-AzureApiEngine',
            'Stop-AzureApiEngine',
            'Remove-AzureApiEngine',
            'Connect-AzureApiEngine',
            'Invoke-AzureApiRequest',
            'Resolve-AzureTenantId'
        )]
        [string] $Name,

        [hashtable] $Parameters = @{},

        [AllowNull()]
        [System.Management.Automation.CommandInfo] $Command = $null
    )

    # Befehl bei Bedarf auflösen und seine Modulzugehörigkeit verifizieren.
    if ($null -eq $Command) {
        $Command = Get-GovernanceEngineCommand -Name $Name
    }

    Assert-GovernanceEngineCommand -Name $Name -Command $Command

    # Im Produktivmodus das gebundene CommandInfo, im Testmodus den Stub-Namen für Pester-Mocks aufrufen.
    if ($null -ne $script:GovernanceEngineModule) {
        & $Command @Parameters
        return
    }

    & $Name @Parameters
}

function Format-GovernanceAssemblyIdentity {
    <#
    .SYNOPSIS
    Formatiert Typname, Assembly-Vollname und Speicherort eines .NET-Typs für präzise Typkonflikt-Diagnosen.

    .DESCRIPTION
    Diese Diagnosefunktion unterstützt Assert-GovernanceTypeIdentity und New-GovernanceEngine bei der Fehlerausgabe,
    falls in einer Sitzung zwei gleichnamige Typen aus unterschiedlichen Assemblies geladen wurden. Sie arbeitet rein
    lokal im Speicher ohne Bezug zu Master001 oder einem Member-Tenant, verändert keinen Zustand und ruft Microsoft
    Graph nicht auf.

    .PARAMETER Type
    Der zu beschreibende .NET-Typ. Darf $null sein.

    .OUTPUTS
    System.String. Die lesbare Beschreibung aus Typname, Assembly und Dateipfad.

    .NOTES
    Kennzeichnet dynamische In-Memory-Assemblies explizit, wenn Assembly.Location leer ist.
    #>
    param(
        [AllowNull()]
        [System.Type] $Type
    )

    if ($null -eq $Type) {
        return '<null>'
    }

    $location = [string] $Type.Assembly.Location

    if ([string]::IsNullOrWhiteSpace($location)) {
        $location = '<kein Dateipfad, dynamische Assembly>'
    }

    return "$($Type.FullName) aus $($Type.Assembly.FullName), Location=$location"
}

function Assert-GovernanceTypeIdentity {
    <#
    .SYNOPSIS
    Prüft, dass ein erzeugtes Konfigurationsobjekt exakt dieselbe .NET-Typidentität besitzt wie der Cmdlet-Parameter.

    .DESCRIPTION
    Diese Sicherheitsprüfung stellt beim Erzeugen der RetryPolicyConfig in New-GovernanceEngine sicher, dass das Objekt
    aus exakt derselben Assembly stammt, die das geladene Engine-Cmdlet erwartet. Sie läuft vor dem Start einer
    Master001- oder Member-Sitzung rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und bricht bei Abweichung mit
    beiden Assembly-Identitäten ab.

    .PARAMETER Value
    Die erzeugte Instanz, deren Laufzeittyp geprüft wird.

    .PARAMETER ExpectedType
    Der ParameterType des Ziel-Cmdlets.

    .OUTPUTS
    Kein Rückgabewert. Löst bei abweichender Typidentität eine Ausnahme aus.

    .NOTES
    Verhindert schwer auffindbare Bindungsfehler zwischen dynamischen Testtypen und der produktiven Engine-DLL.
    #>
    param(
        [AllowNull()]
        [object] $Value,

        [Parameter(Mandatory)]
        [System.Type] $ExpectedType
    )

    $actualType = if ($null -eq $Value) { $null } else { $Value.GetType() }

    if ($actualType -ne $ExpectedType) {
        throw (
            'Die Typidentität von RetryPolicyConfig ist ungültig. Erwartet: ' +
            "$(Format-GovernanceAssemblyIdentity -Type $ExpectedType); erzeugt: " +
            "$(Format-GovernanceAssemblyIdentity -Type $actualType)."
        )
    }
}

function New-GovernanceEngine {
    <#
    .SYNOPSIS
    Erstellt, konfiguriert und startet eine einzelne AzureApiEngine-Instanz für alle Tenants des aktuellen Laufs.

    .DESCRIPTION
    Diese Lebenszyklusfunktion initialisiert zu Beginn jedes Operator-Skripts (End-to-End-Lauf, Discovery oder
    Einzel-Reconciliation) die gemeinsame In-Memory-Engine für Master001 und alle beteiligten Member-Tenants. Sie
    erzeugt RetryPolicyConfig dynamisch über den Parametertyp von New-AzureApiEngine (ohne fest codierten Typliteral),
    setzt DefaultMaxAttempts auf 1, deaktiviert Batching, ValueFlattening und automatisches Paging und startet die
    Engine. Sie führt noch keinen Microsoft-Graph-Aufruf aus und verändert keinen Tenant-Zustand. Scheitert der Start,
    räumt sie die Instanz sofort über Stop-GovernanceEngine ab.

    .OUTPUTS
    System.Object. Die gestartete Engine-Instanz für Sitzungen und Graph-Anfragen.

    .NOTES
    Aufrufer müssen die zurückgegebene Engine immer in einem finally-Block an Stop-GovernanceEngine übergeben.
    #>
    param()

    # Parametertyp von RetryPolicyConfig direkt vom gebundenen Cmdlet ermitteln und per Activator instanziieren.
    $engineCommand = Get-GovernanceEngineCommand -Name 'New-AzureApiEngine'
    Assert-GovernanceEngineCommand -Name 'New-AzureApiEngine' -Command $engineCommand
    $retryPolicyParameter = $engineCommand.Parameters['RetryPolicyConfig']

    if ($null -eq $retryPolicyParameter -or $null -eq $retryPolicyParameter.ParameterType) {
        throw "Das Engine-Cmdlet 'New-AzureApiEngine' besitzt keinen auswertbaren Parameter 'RetryPolicyConfig'."
    }

    $retryPolicyType = $retryPolicyParameter.ParameterType

    try {
        $retryPolicy = [System.Activator]::CreateInstance($retryPolicyType)
    }
    catch {
        $detail = Protect-SensitiveText -Value $_.Exception.Message
        throw (
            'Die RetryPolicyConfig für New-AzureApiEngine konnte nicht als ' +
            "$(Format-GovernanceAssemblyIdentity -Type $retryPolicyType) erzeugt werden: $detail"
        )
    }

    # Einen einzigen Versuch in der Engine erzwingen, damit Wiederholungen ausschließlich in Invoke-MgGraphRequest stattfinden.
    Assert-GovernanceTypeIdentity -Value $retryPolicy -ExpectedType $retryPolicyType
    $retryPolicy.DefaultMaxAttempts = 1
    $retryPolicy.Rules.Clear()

    $engineParameters = @{
        RetryPolicyConfig = $retryPolicy
        DisableBatch      = $true
        ValueFlattening   = 'NoFlatten'
        PagingMode        = 'Manual'
        FullErrorSummary  = $true
        Concurrency       = 2
    }
    $engineCommandParameters = @{
        Name       = 'New-AzureApiEngine'
        Command    = $engineCommand
        Parameters = $engineParameters
    }
    $engine = Invoke-GovernanceEngineCommand @engineCommandParameters

    # Engine starten; bei einem Fehler sofort sauber freigeben.
    try {
        Invoke-GovernanceEngineCommand -Name 'Start-AzureApiEngine' -Parameters @{ Engine = $engine }
    }
    catch {
        Stop-GovernanceEngine -Engine $engine
        throw
    }

    return $engine
}

function Stop-GovernanceEngine {
    <#
    .SYNOPSIS
    Stoppt eine laufende AzureApiEngine-Instanz und gibt ihre Ressourcen und In-Memory-Tokens sauber frei.

    .DESCRIPTION
    Diese Aufräumfunktion wird im finally-Block jedes Operator-Skripts nach Abschluss oder Abbruch der Master001- und
    Member-Operationen aufgerufen. Sie ruft Stop-AzureApiEngine und Remove-AzureApiEngine auf, führt keinen
    Microsoft-Graph-Aufruf aus und verändert keinen Tenant-Zustand. Etwaige Fehler beim Stoppen werden als Warnung
    protokolliert, damit eine vorangegangene Fachausnahme niemals verdeckt wird.

    .PARAMETER Engine
    Die zu beendende Engine-Instanz aus New-GovernanceEngine. Darf $null sein.

    .OUTPUTS
    Kein Rückgabewert. Beendet Hintergrundaufgaben und verwirft gehaltene Tokens im Arbeitsspeicher.

    .NOTES
    Bei $null kehrt die Funktion sofort zurück, sodass sie in jedem finally-Block gefahrlos aufrufbar ist.
    #>
    param(
        [AllowNull()]
        [object] $Engine
    )

    if ($null -eq $Engine) {
        return
    }

    # Hintergrundverarbeitung der Engine innerhalb des Zeitlimits anhalten.
    try {
        Invoke-GovernanceEngineCommand -Name 'Stop-AzureApiEngine' -Parameters @{
            Engine         = $Engine
            TimeoutSeconds = 30
        }
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht sauber stoppen: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }

    # Engine-Objekt und gehaltene MSAL-Clients im Speicher freigeben.
    try {
        Invoke-GovernanceEngineCommand -Name 'Remove-AzureApiEngine' -Parameters @{ Engine = $Engine }
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht freigeben: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }
}

function Resolve-GovernanceTenantId {
    <#
    .SYNOPSIS
    Löst einen Tenant-FQDN oder eine Tenant-GUID ohne Anmeldung über den öffentlichen Metadatenendpunkt zur GUID auf.

    .DESCRIPTION
    Diese Vorprüfungsfunktion ermittelt vor der interaktiven Anmeldung die kanonische Tenant-GUID (Format D in
    Kleinbuchstaben) für Master001 und alle Member-Tenants über Resolve-AzureTenantId. Sie liest ausschließlich
    öffentliche OpenID-Metadaten von login.microsoftonline.com, ruft Microsoft Graph nicht auf und verändert keinen
    Tenant-Zustand. Bei ungültigem Bezeichner oder nicht erreichbarem Endpunkt protokolliert sie eine Warnung und gibt
    $null zurück. Erfolgreiche Auflösungen werden je Toolkit-Sitzung zwischengespeichert, sodass jeder FQDN höchstens
    einmal über den OpenID-Metadatenendpunkt aufgelöst wird. Fehlgeschlagene Auflösungen werden nur innerhalb des
    laufenden Fachlaufs gemerkt, damit ein späterer Menüschritt sie nach einer vorübergehenden Störung erneut versuchen kann.

    .PARAMETER Tenant
    Der aufzulösende primäre Domänenname (FQDN) oder eine Tenant-GUID.

    .OUTPUTS
    System.String oder $null. Die kleingeschriebene Tenant-GUID im Format D oder $null im Fehlerfall.

    .NOTES
    Die einheitliche Kleinschreibung stellt sicher, dass spätere MSAL-Cache-Zugriffe denselben Client-Schlüssel treffen.
    Der Zwischenspeicher enthält ausschließlich Tenant-IDs, keine Tokens und keine Anmeldedaten.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Tenant
    )

    if (-not (Test-TenantIdentifier -Value $Tenant)) {
        return $null
    }

    $cacheKey = $Tenant.Trim().ToLowerInvariant()
    $cache = Get-GovernanceTenantIdResolutionCache

    if ($cache.ContainsKey($cacheKey)) {
        return [string] $cache[$cacheKey]
    }

    if ($script:GovernanceTenantIdFailureCache.ContainsKey($cacheKey)) {
        return $null
    }

    # Öffentliche Tenant-Auflösung über die Engine mit festem Zeitlimit ausführen.
    $resolved = ''
    $engineFailed = $false

    try {
        $resolved = [string] (Invoke-GovernanceEngineCommand -Name 'Resolve-AzureTenantId' -Parameters @{
                Tenant         = $Tenant.Trim()
                TimeoutSeconds = 20
            })
    }
    catch {
        $engineFailed = $true
        $detail = Protect-SensitiveText -Value $_.Exception.Message
        Write-Log -Level WARN -Message "Die Tenant-ID zu '$Tenant' konnte nicht aufgelöst werden: $detail"
    }

    if (-not $engineFailed -and $resolved -notmatch $script:GuidPattern) {
        Write-Log -Level WARN -Message (
            "Die Auflösung von '$Tenant' lieferte keine gültige Tenant-ID."
        )
        $resolved = ''
    }

    if ([string]::IsNullOrWhiteSpace($resolved)) {
        $script:GovernanceTenantIdFailureCache[$cacheKey] = $true
        return $null
    }

    $resolvedTenantId = ([guid] $resolved).ToString('D')
    $cache[$cacheKey] = $resolvedTenantId

    return $resolvedTenantId
}

function Get-GovernanceTenantIdResolutionCache {
    <#
    .SYNOPSIS
    Liefert den Zwischenspeicher für erfolgreiche Tenant-ID-Auflösungen der aktuellen Toolkit-Sitzung.

    .DESCRIPTION
    Diese rein lokale Hilfsfunktion stellt einen fallunabhängigen Zwischenspeicher bereit. Innerhalb einer gestarteten
    Toolkit-Sitzung hängt er am Sitzungskontext und lebt damit genau so lange wie die Sitzung; er überlebt die
    fokussierten Skriptaufrufe der Menüoperationen. Bei einem direkten Skriptaufruf ohne Toolkit-Kontext gilt der
    Zwischenspeicher des jeweiligen Laufs. Gespeichert werden ausschließlich normalisierte Tenant-IDs.

    .OUTPUTS
    System.Collections.Generic.Dictionary[string, object]. Der gemeinsame Auflösungs-Cache.

    .NOTES
    Reset-GovernanceRunState leert nur den Zwischenspeicher des Direktlaufs, niemals den der Toolkit-Sitzung.
    #>
    param()

    $context = Get-GovernanceToolkitSessionContext

    if ($null -eq $context) {
        return $script:GovernanceTenantIdResolutionCache
    }

    if ($null -eq $context.PSObject.Properties['TenantIdResolutionCache']) {
        $context | Add-Member -MemberType NoteProperty -Name 'TenantIdResolutionCache' -Value (
            [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        )
    }

    return $context.PSObject.Properties['TenantIdResolutionCache'].Value
}

# ---------------------------------------------------------------------------
# Zentraler Microsoft-Graph-HTTP-Transport und Seitenauflösung
# ---------------------------------------------------------------------------

function Invoke-MgGraphRequest {
    <#
    .SYNOPSIS
    Führt eine einzelne Microsoft-Graph-HTTP-Anfrage über die authentifizierte AzureApiEngine-Sitzung aus.

    .DESCRIPTION
    Invoke-MgGraphRequest ist nach der Authentifizierung der zentrale Graph-Transport des Toolkits. Die Funktion
    verwendet keine zweite Authentifizierung: Ziel-Tenant und Engine stammen ausschließlich aus der bereits
    angemeldeten AzureApiEngine-Sitzung. Unter -WhatIf blockiert sie jeden
    nicht-lesenden Aufruf. Drosselung, Replikationsverzögerungen, Propagations-404 und das einmalige HTTP-403-Fenster
    nach PIM-Aktivierungen werden gezielt wiederholt; übrige Fehler gehen strukturiert an den Aufrufer.

    .PARAMETER Method
    Die HTTP-Methode des Graph-Aufrufs: GET (lesend), POST (anlegen/aktivieren) oder PATCH (annehmen/beenden).

    .PARAMETER Uri
    Die vollständige Microsoft-Graph-URL (v1.0; beim Anlegen eines Governance Requests in New-GovernanceRequest beta).

    .PARAMETER Body
    Optionaler Anfragekörper für POST oder PATCH; Objekte werden bis Tiefe 30 nach JSON serialisiert.

    .PARAMETER Headers
    Optionale zusätzliche HTTP-Anfrageheader. Ein übergebener Nullwert gilt als nicht angegeben.

    .PARAMETER ResponseMetadata
    Optionale, vom Aufrufer bereitgestellte Hashtable. Ist sie angegeben, trägt die Funktion nach Erfolg oder vor dem
    Auslösen eines Fehlers ausschließlich sichere Korrelationswerte ein: StatusCode, RequestId und ClientRequestId
    (nur bei gültigem ID-Format). Tokens, Autorisierungsheader und Antwortkörper werden nie übernommen.

    .OUTPUTS
    PSCustomObject oder $null. Der deserialisierte Antwortkörper von Microsoft Graph (bei HTTP 204 leer).

    .NOTES
    Ohne aktive Use-GovernanceSession bricht die Funktion sofort vor dem ersten HTTP-Aufruf ab.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [AllowNull()]
        [hashtable] $Headers,

        [AllowNull()]
        [hashtable] $ResponseMetadata
    )

    # Aktive Sitzung und -WhatIf-Schutz vor dem Aufbau der Anfrage prüfen.
    $session = $script:ActiveSession

    if ($null -eq $session) {
        throw (
            'Invoke-MgGraphRequest wurde ohne aktive Governance-Sitzung aufgerufen. Jeder Graph-Aufruf muss innerhalb von ' +
            'Use-GovernanceSession laufen, damit der Tenant eindeutig ist.'
        )
    }

    if ($WhatIfPreference -and $Method -ne 'GET') {
        throw "Unter -WhatIf sind nur lesende Graph-Aufrufe zulässig; $Method $Uri wurde nicht gesendet."
    }

    # Anfrageparameter für die Engine inkl. optionalem JSON-Body und Headern vorbereiten.
    $requestParameters = @{
        Engine         = $session.Engine
        TenantId       = $session.TenantId
        Url            = $Uri
        Method         = $Method
        TimeoutSeconds = $script:GraphRequestTimeoutSeconds
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = if ($Body -is [string]) {
            $Body
        }
        else {
            ConvertTo-Json -InputObject $Body -Depth 30 -Compress
        }
    }

    if ($PSBoundParameters.ContainsKey('Headers') -and $null -ne $Headers) {
        $requestParameters.Headers = $Headers
    }

    # Wiederholungskennzeichen und gebundenes Engine-Cmdlet vor der Versuchsschleife bestimmen.
    $propagationRead = ($Method -eq 'GET') -and ($Uri -match '/tenantGovernance/governance(Invitations|Requests)')
    $tenantGovernanceCall = $Uri -match '/tenantGovernance/'
    $maximumAttempts = $script:GraphMaximumAttempts
    $maximumRetries = $maximumAttempts - 1

    $requestCommand = Get-GovernanceEngineCommand -Name 'Invoke-AzureApiRequest'

    # Technische Graph-Spur: Methode, API-Version, Pfad und Tenant-Kontext vor dem ersten Versuch.
    $traceUri = [string] $Uri
    $traceApiVersion = if ($traceUri -match '/beta/') { 'beta' } else { 'v1.0' }
    $tracePath = $traceUri -replace '^https?://[^/]+/', '/'
    Write-GovernanceTrace -Category GRAPH -Message "$Method $traceApiVersion $tracePath (Tenant: $($session.TenantFqdn))"

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        try {
            # Die Engine kann null, genau ein Ergebnisobjekt oder mehrere Ergebnisobjekte liefern. Die äußere
            # Array-Subexpression ist bewusst außerhalb des if-Ausdrucks, weil PowerShell bei einem einphasigen
            # if-Resultat die innere Sammlung sonst pipelinebedingt auf ein einzelnes Engine-Ergebnis ausrollen kann.
            [object[]] $results = @(
                if ($null -ne $script:GovernanceEngineModule) {
                    & $requestCommand @requestParameters
                }
                else {
                    Invoke-AzureApiRequest @requestParameters
                }
            )
        }
        catch {
            $detail = Protect-SensitiveText -Value $_.Exception.Message
            $friendlyMessage = (
                "Die Anfrage $Method $Uri an Microsoft Graph wurde nicht abgeschlossen (Zeitüberschreitung nach " +
                "$($script:GraphRequestTimeoutSeconds) Sekunden oder Abbruch): $detail"
            )

            if ($null -ne $_.Exception.Data) {
                $_.Exception.Data['GovernanceFriendlyMessage'] = $friendlyMessage
            }

            Register-GovernanceOperationError -ErrorRecord $_
            throw
        }

        [object[]] $failed = @($results | Where-Object { -not $_.Success })
        $reference = if (@($failed).Count -gt 0) {
            $failed[0]
        }
        elseif (@($results).Count -gt 0) {
            $results[0]
        }
        else {
            $null
        }

        if ($null -eq $reference) {
            throw "Die AzureApiEngine hat keine Antwort für $Method $Uri geliefert."
        }

        if ($reference.Success) {
            # Technische Erfolgsspur mit Status und, sofern vorhanden, sicheren Korrelationswerten.
            $traceHeaders = Get-SafeProperty -InputObject $reference -Name 'Headers'
            $traceRequestId = Get-GraphHeaderValue -Headers $traceHeaders -Name 'request-id'
            $traceClientRequestId = Get-GraphHeaderValue -Headers $traceHeaders -Name 'client-request-id'
            $traceStatus = [int] (Get-SafeProperty -InputObject $reference -Name 'StatusCode' -Default 0)
            $traceText = "HTTP $traceStatus"

            if ($traceRequestId -match $script:SafeIdPattern) {
                $traceText += " (request-id: $traceRequestId)"
            }

            if ($traceClientRequestId -match $script:SafeIdPattern) {
                $traceText += " (client-request-id: $traceClientRequestId)"
            }

            Write-GovernanceTrace -Category GRAPH -Message $traceText

            # Nur auf ausdrücklichen Wunsch sichere Korrelationswerte der erfolgreichen Antwort an den Aufrufer geben.
            if ($null -ne $ResponseMetadata) {
                $successHeaders = Get-SafeProperty -InputObject $reference -Name 'Headers'
                $successRequestId = Get-GraphHeaderValue -Headers $successHeaders -Name 'request-id'
                $successClientRequestId = Get-GraphHeaderValue -Headers $successHeaders -Name 'client-request-id'
                $ResponseMetadata['StatusCode'] = [int] (Get-SafeProperty -InputObject $reference -Name 'StatusCode' -Default 0)
                $ResponseMetadata['RequestId'] = if ($successRequestId -match $script:SafeIdPattern) { $successRequestId } else { '' }
                $ResponseMetadata['ClientRequestId'] = if ($successClientRequestId -match $script:SafeIdPattern) {
                    $successClientRequestId
                }
                else {
                    ''
                }
            }

            return $reference.Body
        }

        # Transportfehler ohne HTTP-Statuscode (Status 0, etwa geöffneter Circuit Breaker) sofort abbrechen.
        $statusCode = [int] $reference.StatusCode
        $engineError = Protect-SensitiveText -Value $reference.Error

        if ($statusCode -eq 0 -and $engineError -match 'Circuit breaker is open') {
            throw (
                "Der Schutzschalter (Circuit Breaker) der AzureApiEngine ist für den Tenant '$($session.TenantFqdn)' " +
                'geöffnet, nachdem mehrere Anfragen nacheinander mit einem HTTP-Fehler endeten. ' +
                "$Method $Uri wurde nicht gesendet; es erfolgt kein erneuter Versuch."
            )
        }

        if ($statusCode -eq 0) {
            throw (
                "Microsoft Graph war nicht erreichbar oder die Anfrage wurde abgebrochen ($Method $Uri): " +
                "$engineError"
            )
        }

        # Strukturierten Graph-Fehlerdatensatz inkl. sicherer request-id/client-request-id aufbauen und Wiederholbarkeit prüfen.
        $fallbackMessage = if ($engineError) { $engineError } else { "HTTP $statusCode" }
        $errorInfo = Get-GraphErrorInfo -Value $reference.Body -FallbackMessage $fallbackMessage
        $message = $errorInfo.Message

        if ($message.Length -gt 600) {
            $message = $message.Substring(0, 600) + '…'
        }

        $requestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'request-id'

        if (-not $requestId) {
            $requestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'x-ms-request-id'
        }

        if ($requestId -and $requestId -notmatch $script:SafeIdPattern) {
            $requestId = ''
        }

        $clientRequestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'client-request-id'

        if (-not $clientRequestId) {
            $clientRequestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'x-ms-client-request-id'
        }

        if ($clientRequestId -and $clientRequestId -notmatch $script:SafeIdPattern) {
            $clientRequestId = ''
        }

        if ($requestId) {
            $message += " (request-id: $requestId)"
        }

        $record = New-GraphHttpErrorRecord -StatusCode $statusCode -Code $errorInfo.Code -Message $message
        $record.Exception.Data['GraphStatusCode'] = $statusCode

        if ($requestId) {
            $record.Exception.Data['GraphRequestId'] = $requestId
            $record.Exception.Data['request-id'] = $requestId
        }

        if ($clientRequestId) {
            $record.Exception.Data['GraphClientRequestId'] = $clientRequestId
            $record.Exception.Data['ClientRequestId'] = $clientRequestId
        }

        if ($null -ne $ResponseMetadata) {
            $ResponseMetadata['StatusCode'] = $statusCode
            $ResponseMetadata['RequestId'] = [string] $requestId
            $ResponseMetadata['ClientRequestId'] = [string] $clientRequestId
        }

        $errorText = Get-GraphErrorText -ErrorRecord $record

        $throttled = $statusCode -eq 429
        $groupNotReplicated = $errorText -match '(?i)Group\s+[0-9a-f-]{36}\s+does not exist'
        $notYetVisible = $propagationRead -and ($statusCode -eq 404)
        $forbiddenAfterActivation = (
            $statusCode -eq 403 -and $tenantGovernanceCall -and [int] $session.ForbiddenRetryRemaining -gt 0
        )
        $retryable = $throttled -or $groupNotReplicated -or $notYetVisible -or $forbiddenAfterActivation

        if (-not $retryable -or $attempt -eq $maximumAttempts) {
            # Technische Fehlerspur auf INFO-Ebene: Aufrufer behandeln 403/404 fachlich, die autoritative
            # Fehlermeldung bleibt der strukturierte ErrorRecord.
            Write-GovernanceTrace -Category ERROR -Message (
                "HTTP $statusCode für $Method $tracePath" +
                $(if ($requestId) { " (request-id: $requestId)" } else { '' }) +
                $(if ($clientRequestId) { " (client-request-id: $clientRequestId)" } else { '' })
            )
            throw $record
        }

        # Gezielte Wartezeit (4, 8, 16, maximal 30 Sekunden) protokollieren und vor dem nächsten Versuch abwarten.
        $delay = [int] [Math]::Min($script:GraphMaximumDelaySeconds, [Math]::Pow(2, $attempt + 1))

        if ($throttled) {
            $reason = 'Graph-Drosselung erkannt'
        }
        elseif ($groupNotReplicated) {
            $reason = 'Eine neu angelegte Gruppe ist noch nicht repliziert'
        }
        elseif ($notYetVisible) {
            $reason = 'Die Ressource ist noch nicht sichtbar (Propagation)'
        }
        else {
            $session.ForbiddenRetryRemaining = [int] $session.ForbiddenRetryRemaining - 1
            $reason = 'HTTP 403 kurz nach der PIM-Rollenaktivierung (Verzeichnisreplikation); einmaliger weiterer Versuch'
        }

        Write-GovernanceTrace -Category GRAPH -Level WARN -Message "$reason. Erneuter Versuch in $delay Sekunden ($attempt/$maximumRetries)."
        Start-Sleep -Seconds $delay
    }
}

function Invoke-Graph {
    <#
    .SYNOPSIS
    Bewahrt den bestehenden internen Aufrufnamen und leitet jede Anfrage an Invoke-MgGraphRequest weiter.

    .DESCRIPTION
    Diese Kompatibilitätsfunktion wird von den unveränderten Governance-Fachfunktionen in Master001- und
    Member-Sitzungen genutzt. Sie führt selbst keine Authentifizierung, keine zweite Graph-Implementierung und keine
    zusätzliche Fehlerbehandlung ein; nach Parameter-Splatting delegiert sie ausschließlich an
    Invoke-MgGraphRequest, das den bereits authentifizierten AzureApiEngine-Kontext nutzt. Sie liest oder verändert
    deshalb genau dieselbe Graph-Ressource wie der aufrufende Fachschritt.

    .PARAMETER Method
    Die HTTP-Methode GET, POST oder PATCH.

    .PARAMETER Uri
    Die vollständige Microsoft-Graph-URI des bestehenden Fachaufrufs.

    .PARAMETER Body
    Optionaler Anfragekörper für POST oder PATCH.

    .PARAMETER Headers
    Optionale zusätzliche HTTP-Anfrageheader. Ein Nullwert gilt als nicht angegeben.

    .PARAMETER ResponseMetadata
    Optionale Hashtable für sichere Korrelationswerte (StatusCode, RequestId, ClientRequestId); wird unverändert an
    Invoke-MgGraphRequest weitergereicht.

    .OUTPUTS
    PSCustomObject oder $null. Das unveränderte Rückgabeobjekt von Invoke-MgGraphRequest.

    .NOTES
    Rein technischer Kompatibilitätsalias; sämtliche Authentifizierungs-, Wiederholungs- und Fehlereigenschaften bleiben in Invoke-MgGraphRequest zentralisiert.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [AllowNull()]
        [hashtable] $Headers,

        [AllowNull()]
        [hashtable] $ResponseMetadata
    )

    # Die vorhandene Fachlogik bleibt unverändert; der Aufruf führt immer in den zentralen engine-basierten Transport.
    $requestParameters = @{
        Method = $Method
        Uri    = $Uri
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = $Body
    }

    if ($PSBoundParameters.ContainsKey('Headers') -and $null -ne $Headers) {
        $requestParameters.Headers = $Headers
    }

    if ($PSBoundParameters.ContainsKey('ResponseMetadata') -and $null -ne $ResponseMetadata) {
        $requestParameters.ResponseMetadata = $ResponseMetadata
    }

    Invoke-MgGraphRequest @requestParameters
}

function Get-GraphCollection {
    <#
    .SYNOPSIS
    Liest alle Seiten einer mehrteiligen Microsoft-Graph-Listenressource über @odata.nextLink vollständig ein.

    .DESCRIPTION
    Diese lesende Transportfunktion ruft für Templates, Beziehungen, Einladungen, Requests und PIM-Zuweisungen in
    Master001 oder einem Member-Tenant fortlaufend den kompatiblen Graph-Transport mit GET auf, bis keine Folgeseite (@odata.nextLink) mehr
    vorliegt. Sie verändert niemals Daten im Tenant und gibt die Elemente aus den value-Arrays einzeln in die Pipeline
    aus. Fehler aus Invoke-MgGraphRequest werden unverändert an den Aufrufer durchgereicht.

    .PARAMETER Uri
    Die Start-URL der abzufragenden Microsoft-Graph-Sammlung.

    .PARAMETER Headers
    Optionale zusätzliche HTTP-Anfrageheader, die bei jeder Seitenabfrage mitgesendet werden.

    .OUTPUTS
    System.Object. Die einzelnen Elemente aller gelesenen Seiten; Aufrufer fassen den Aufruf mit @(...) ein.

    .NOTES
    Erfordert genau wie Invoke-MgGraphRequest eine aktive Use-GovernanceSession für den Ziel-Tenant.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [hashtable] $Headers
    )

    # Seitenweise über @odata.nextLink iterieren, weil die Engine bewusst auf PagingMode Manual konfiguriert ist.
    $pageUri = $Uri

    while ($pageUri) {
        $requestParameters = @{
            Method = 'GET'
            Uri    = $pageUri
        }

        if ($PSBoundParameters.ContainsKey('Headers')) {
            $requestParameters.Headers = $Headers
        }

        $page = Invoke-Graph @requestParameters

        foreach ($item in @(Get-SafeArray -InputObject $page -Name 'value')) {
            $item
        }

        $nextLink = Get-SafeProperty -InputObject $page -Name '@odata.nextLink'
        $pageUri = if ($nextLink) { [string] $nextLink } else { $null }
    }
}

function Get-GovernanceCompleteGraphCollection {
    <#
    .SYNOPSIS
    Liest eine Microsoft-Graph-Listenressource vollständig paginiert mit Wiederholungsschutz und ID-Deduplizierung.

    .DESCRIPTION
    Diese lesende Transportfunktion bedient das gemeinsame Live-Inventar (Templates und Beziehungen aus Master001). Sie
    folgt @odata.nextLink bis zum Ende, merkt besuchte Seitenadressen und bricht bei einem wiederholten nextLink
    kontrolliert ab, statt endlos zu lesen. Elemente mit derselben ID werden nur einmal übernommen; Elemente ohne ID
    bleiben als eigenständige Einträge erhalten. Fehler des Graph-Transports werden unverändert an den Aufrufer
    durchgereicht, damit die bestehende Fehlerführung greift. Die Funktion verändert keinen Tenant-Zustand.

    .PARAMETER Uri
    Die Start-URL der Graph-Sammlung.

    .PARAMETER IdProperty
    Die Eigenschaft, über die Seiteninhalte dedupliziert werden (Standard: id).

    .OUTPUTS
    PSCustomObject mit Items, PageCount, NextLinkRepeated, Complete und Error.

    .NOTES
    Bei einem wiederholten nextLink bleibt der bis dahin gelesene Datenstand erhalten; Complete ist dann $false und
    Error nennt die wiederholte Adresse. Das Ergebnis wird als einzelnes Objekt zurückgegeben, nicht aufgerollt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [ValidateNotNullOrEmpty()]
        [string] $IdProperty = 'id'
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $visitedPages = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $pageUri = $Uri
    $pageCount = 0
    $complete = $true
    $errorText = ''

    while (-not [string]::IsNullOrWhiteSpace($pageUri)) {
        if (-not $visitedPages.Add($pageUri)) {
            $complete = $false
            $errorText = "Der @odata.nextLink wiederholt sich und die Paginierung wurde abgebrochen: $pageUri"
            break
        }

        $pageCount++
        $page = Invoke-Graph -Method GET -Uri $pageUri

        foreach ($item in @(Get-SafeArray -InputObject $page -Name 'value')) {
            $itemId = if ($null -eq $item) { '' } else { [string] (Get-SafeProperty -InputObject $item -Name $IdProperty) }

            if (-not [string]::IsNullOrWhiteSpace($itemId) -and -not $seenIds.Add($itemId)) {
                continue
            }

            $items.Add($item)
        }

        $nextLink = [string] (Get-SafeProperty -InputObject $page -Name '@odata.nextLink')
        $pageUri = if ([string]::IsNullOrWhiteSpace($nextLink)) { '' } else { $nextLink }
    }

    return [pscustomobject]@{
        Items            = $items.ToArray()
        PageCount        = $pageCount
        NextLinkRepeated = -not $complete
        Complete         = $complete
        Error            = $errorText
    }
}
