using System;
using System.IO;
using System.Management.Automation;
using System.Reflection;
using System.Text.Json;
using AzureApiEngine.Logging;

namespace AzureApiEngine.Commands;

/// <summary>
/// Erstellt eine neue <see cref="AzureApiEngine"/>-Instanz
/// für parallele Azure-API-Requests (Microsoft Graph / Azure Resource Manager / KeyVault / Storage).
/// </summary>
/// <remarks>
/// <para>
/// Es gibt zwei Konfigurationsmodi für globale Retry-Einstellungen:
/// </para>
/// <list type="bullet">
///   <item>
///     <description>
///       <b>DefaultConfig (Standard)</b> – über <c>-RetryCount</c> und
///       <c>-RetryDelaySeconds</c> werden die Defaultwerte der
///       <see cref="AzureApiRetryPolicyConfig"/> gesetzt
///       (<see cref="AzureApiRetryPolicyConfig.DefaultMaxAttempts"/> und
///       <see cref="AzureApiRetryPolicyConfig.DefaultMinDelaySeconds"/>).
///       Die Statuscode-Regeln aus dem Profil (z.B. für 429/502/503/504)
///       bleiben erhalten.
///     </description>
///   </item>
///   <item>
///     <description>
///       <b>PolicyConfig</b> – über <c>-RetryPolicyConfig</c> wird eine
///       vollständig vorbereitete <see cref="AzureApiRetryPolicyConfig"/>
///       verwendet. Sie überschreibt Profil-Defaults vollständig im Bereich
///       der Retry-Konfiguration.
///     </description>
///   </item>
/// </list>
/// <para>
/// Standardmäßig werden:
/// </para>
/// <list type="bullet">
///   <item><description>Response-Bodies als Objekte geliefert (<see cref="AzureApiEngineOptions.DefaultResultBodyType"/> = Object).</description></item>
///   <item><description>Graph-Batching aktiviert (<see cref="AzureApiEngineOptions.EnableGraphBatch"/> = true).</description></item>
///   <item><description>automatisches Paging via NextLink aktiviert (<see cref="AzureApiEngineOptions.PagingMode"/> = Auto).</description></item>
///   <item><description>nur die leichte Fehlerzusammenfassung genutzt (<see cref="AzureApiEngineOptions.UseFullErrorSummaryParsing"/> = false).</description></item>
///   <item><description>keine detaillierten Statusinformationen berechnet (<see cref="AzureApiEngineOptions.DetailedStatus"/> = false).</description></item>
/// </list>
/// <para>
/// Die globale Ausgabeform des Response-Bodys (JSON-String vs. Objekt)
/// wird über <see cref="ResultBodyType"/> gesteuert. Das Flattening der
/// "value"-Property wird über <see cref="ValueFlattening"/> gesteuert.
/// Der globale Paging-Modus wird über <see cref="PagingMode"/> konfiguriert.
/// </para>
/// <para>
/// Für die Identity-Konfiguration gibt es drei Ebenen:
/// </para>
/// <list type="bullet">
///   <item>
///     <description>
///       <b>IdentityConfig</b> – JSON-basierte Identity-Konfiguration im
///       <see cref="AzureApiIdentityConfig"/>-Format. Sie kann entweder als
///       Pfad zu einer JSON-Datei (string) oder als bereits deserialisiertes
///       Objekt übergeben werden.
///     </description>
///   </item>
///   <item>
///     <description>
///       <b>StorageTableConfig</b> – Storage-Table-Konfiguration, mit der
///       ein <see cref="ServicePrincipalCatalog"/> geladen wird.
///       Wenn sowohl IdentityConfig.StorageTable als auch dieser Parameter
///       gesetzt sind, hat der explizite StorageTableConfig-Parameter Vorrang.
///     </description>
///   </item>
///   <item>
///     <description>
///       <b>DefaultServicePrincipalName / DefaultServicePrincipalClientId</b> –
///       globale Defaults für die Auswahl eines ServicePrincipals.
///       Diese Parameter übersteuern Werte aus der IdentityConfig.
///     </description>
///   </item>
/// </list>
/// <para>
/// Zusätzlich können beim Erstellen der Engine Logging-Optionen gesetzt werden:
/// <see cref="EnableConsoleLogging"/>, <see cref="EnablePsLogger"/>,
/// <see cref="EnableFileLogging"/> und <see cref="LogLevel"/>. Dies entspricht
/// funktional einem direkten Aufruf von <c>Set-AzureApiLogging</c> nach der
/// Engine-Erstellung, wird jedoch bereits im Konstruktorpfad berücksichtigt.
/// </para>
/// </remarks>
/// <example>
///   <code>
///   # Standardprofil mit Profil-Defaults für Retry, Body als Objekt
///   $engine = New-AzureApiEngine -Concurrency 16
///
///   # Profil
///   $engine = New-AzureApiEngine -Profile HighThroughput
///
///   # Explizite RetryPolicyConfig (PolicyConfig)
///   $policy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
///   $policy.DefaultMaxAttempts = 2
///   $policy.DefaultMinDelaySeconds = 1
///   $engine = New-AzureApiEngine -RetryPolicyConfig $policy
///
///   # Global: Bodies als Raw-JSON
///   $engine = New-AzureApiEngine -ResultBodyType Json
///
///   # Mit Storage-Table-Konfiguration
///   $cfg = Get-Content .\storagetableconfig.json | ConvertFrom-Json
///   $engine = New-AzureApiEngine -StorageTableConfig $cfg -DefaultServicePrincipalName "GraphReader"
///
///   # Mit Identity-Config aus Datei (StorageTable + TenantRegistrations)
///   $engine = New-AzureApiEngine -IdentityConfig .\identityConfig.json
///
///   # Mit Identity-Config als Objekt (z.B. aus ConvertFrom-Json)
///   $idCfg = Get-Content .\identityConfig.json | ConvertFrom-Json |
///            ConvertTo-Json -Depth 10 |
///            [System.Text.Json.JsonSerializer]::Deserialize([AzureApiEngine.AzureApiIdentityConfig], $_)
///   $engine = New-AzureApiEngine -IdentityConfig $idCfg
///
///   # Mit File-Logging beim Erstellen
///   $engine = New-AzureApiEngine -EnableFileLogging -LogFilePath 'C:\Logs\AzureApiEngine.log' -LogLevel Debug
///   </code>
/// </example>
[Cmdlet(VerbsCommon.New, "AzureApiEngine", DefaultParameterSetName = "DefaultConfig")]
[OutputType(typeof(AzureApiEngine))]
public sealed class NewAzureApiEngineCommand : PSCmdlet
{
    // -------------------------
    // Profil / Concurrency / Queue
    // -------------------------

    /// <summary>
    /// Vordefiniertes Profil für typische Szenarien
    /// (<see cref="AzureApiEngineProfile.Default"/>,
    ///  <see cref="AzureApiEngineProfile.HighThroughput"/>,
    ///  <see cref="AzureApiEngineProfile.LowLatency"/>).
    /// Gilt in beiden ParameterSets.
    /// </summary>
    [Parameter(HelpMessage = "Engine-Profil (Default, HighThroughput, LowLatency)")]
    public AzureApiEngineProfile? Profile { get; set; }

    /// <summary>
    /// Anzahl paralleler Worker-Tasks (Standard: 16).
    /// Gilt in beiden ParameterSets.
    /// </summary>
    [Parameter(HelpMessage = "Anzahl paralleler Worker-Tasks (default: 16)")]
    [ValidateRange(1, 256)]
    public int Concurrency { get; set; } = 16;

    /// <summary>
    /// Maximale Queuegröße für eingehende Requests (Standard: 50 000).
    /// Gilt in beiden ParameterSets.
    /// </summary>
    [Parameter(HelpMessage = "Maximale Queuegröße (default: 50 000)")]
    [ValidateRange(1, int.MaxValue)]
    public int MaxQueueSize { get; set; } = 50_000;

    // -------------------------
    // Retry-Konfiguration
    // -------------------------

    /// <summary>
    /// Globale maximale Anzahl Retry-Versuche pro Request (inkl. Erstversuch),
    /// wenn das <c>DefaultConfig</c>-ParameterSet verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Maximale Retry-Versuche pro Request (default: Profilwert, z.B. 5)")]
    [ValidateRange(1, 20)]
    public int RetryCount { get; set; } = 5;

    /// <summary>
    /// Globaler Mindestdelay (Sekunden) zwischen Retry-Versuchen,
    /// wenn das <c>DefaultConfig</c>-ParameterSet verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Globaler Mindestdelay (Sekunden) zwischen Retries")]
    [ValidateRange(0, 600)]
    public int? RetryDelaySeconds { get; set; }

    /// <summary>
    /// Explizite Retry-Policy-Konfiguration für diese Engine.
    /// </summary>
    [Parameter(ParameterSetName = "PolicyConfig",
               Mandatory = true,
               HelpMessage = "Komplette Retry-Policy-Konfiguration (AzureApiRetryPolicyConfig)")]
    public AzureApiRetryPolicyConfig? RetryPolicyConfig { get; set; }

    // -------------------------
    // Body-Handling / Paging / Pipeline
    // -------------------------

    /// <summary>
    /// Globale Standard-Ausgabeform des Response-Bodys in <see cref="AzureApiResult.Body"/>:
    /// Json (string) oder Object (deserialisiert).
    /// </summary>
    [Parameter(HelpMessage = "Globale Ausgabeform des Response-Bodys: Json oder Object (default: Object)")]
    [ValidateSet("Json", "Object", IgnoreCase = true)]
    public string ResultBodyType { get; set; } = "Object";

    /// <summary>
    /// Globale Einstellung für das Flattening der "value"-Property:
    /// Flatten oder NoFlatten.
    /// </summary>
    [Parameter(HelpMessage = "Globale Einstellung für das Flattening der 'value'-Property (Flatten oder NoFlatten, default: NoFlatten)")]
    [ValidateSet("Flatten", "NoFlatten", IgnoreCase = true)]
    public string ValueFlattening { get; set; } = "NoFlatten";

    /// <summary>
    /// Globaler Paging-Modus (NextLink-Handling):
    /// Auto (Standard) oder Manual.
    /// </summary>
    [Parameter(HelpMessage = "Globaler Paging-Modus: Auto (NextLinks automatisch folgen) oder Manual (kein Auto-Paging)")]
    [ValidateSet("Auto", "Manual", IgnoreCase = true)]
    public string PagingMode { get; set; } = "Auto";

    /// <summary>
    /// Wenn gesetzt, wird Graph-Batching global deaktiviert.
    /// </summary>
    [Parameter(HelpMessage = "Graph-Batching global deaktivieren")]
    public SwitchParameter DisableBatch { get; set; }

    /// <summary>
    /// Wenn gesetzt, wird die vollständige Fehlerzusammenfassung aktiviert
    /// (Full JSON-Parsing von Fehlerantworten).
    /// </summary>
    [Parameter(HelpMessage = "Vollständige Fehlerzusammenfassung (Full JSON-Parsing) aktivieren")]
    public SwitchParameter FullErrorSummary { get; set; }

    /// <summary>
    /// Wenn gesetzt, berechnet <see cref="AzureApiEngine.GetStatus"/>
    /// detaillierte Scheduler- und CircuitBreaker-Informationen.
    /// </summary>
    [Parameter(HelpMessage = "Detaillierte Statusinformationen (Scheduler/CircuitBreaker) aktivieren")]
    public SwitchParameter DetailedStatus { get; set; }

    // -------------------------
    // Storage-Table / Identity
    // -------------------------

    /// <summary>
    /// Optional: Storage-Table-Konfiguration als PSObject (z.B. aus JSON-Datei),
    /// die in eine <see cref="StorageTableConfig"/> konvertiert wird.
    /// Wenn zusätzlich <see cref="IdentityConfig"/> gesetzt ist, hat
    /// dieser Parameter Vorrang vor IdentityConfig.StorageTable.
    /// </summary>
    [Parameter(HelpMessage = "Storage-Table-Konfiguration (configTenantId, clientId, certThumb, storageAccountName, tableName)")]
    public PSObject? StorageTableConfig { get; set; }

    /// <summary>
    /// Optional: Identity-Konfiguration im <see cref="AzureApiIdentityConfig"/>-Format.
    /// Dieser Parameter akzeptiert entweder:
    /// <list type="bullet">
    ///   <item><description>einen Pfad (string) zu einer JSON-Datei, oder</description></item>
    ///   <item><description>ein bereits deserialisiertes <see cref="AzureApiIdentityConfig"/>-Objekt.</description></item>
    /// </list>
    /// StorageTableConfig, DefaultServicePrincipalName, DefaultServicePrincipalClientId
    /// und EnableTenantDiscoveryFallback-Parameter übersteuern entsprechende Werte
    /// aus der IdentityConfig.
    /// </summary>
    [Parameter(HelpMessage = "Identity-Konfiguration als Pfad (string) oder AzureApiIdentityConfig-Objekt")]
    public object? IdentityConfig { get; set; }

    /// <summary>
    /// Optionaler Default-ServicePrincipalName für diese Engine.
    /// Exklusiv zu <see cref="DefaultServicePrincipalClientId"/>. Wenn eine
    /// StorageTableConfig oder IdentityConfig.StorageTable angegeben ist,
    /// muss entweder dieser Parameter, <see cref="DefaultServicePrincipalClientId"/>
    /// oder IdentityConfig.defaultServicePrincipal* gesetzt sein.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Globaler Default-ServicePrincipalName (exclusive zu -DefaultServicePrincipalClientId)")]
    [Parameter(ParameterSetName = "PolicyConfig",
               HelpMessage = "Globaler Default-ServicePrincipalName (exclusive zu -DefaultServicePrincipalClientId)")]
    public string? DefaultServicePrincipalName { get; set; }

    /// <summary>
    /// Optionale Default-ClientId (AppId) eines Service Principals für diese Engine.
    /// Exklusiv zu <see cref="DefaultServicePrincipalName"/>.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Globale Default-ClientId (exclusive zu -DefaultServicePrincipalName)")]
    [Parameter(ParameterSetName = "PolicyConfig",
               HelpMessage = "Globale Default-ClientId (exclusive zu -DefaultServicePrincipalName)")]
    public Guid? DefaultServicePrincipalClientId { get; set; }

    /// <summary>
    /// Wenn gesetzt, wird als letzter Fallback versucht, eine TenantId über
    /// den anonymen OpenID-Discovery-Endpunkt zu ermitteln, wenn weder
    /// TokenStore, MSAL-Registrierungen noch Storage-Table-Einträge einen
    /// Tokenpfad liefern. Dieser Parameter übersteuert
    /// IdentityConfig.enableTenantDiscoveryFallback.
    /// </summary>
    [Parameter(HelpMessage = "Optionalen Tenant-Discovery-Fallback (anonymer OpenID-Endpoint) aktivieren")]
    public SwitchParameter EnableTenantDiscoveryFallback { get; set; }

    // -------------------------
    // Logging-Optionen beim Erstellen
    // -------------------------

    /// <summary>
    /// Optional: Console-Logging bereits beim Erstellen der Engine aktivieren.
    /// Entspricht funktional <c>Set-AzureApiLogging -EnableConsole</c>.
    /// </summary>
    [Parameter(HelpMessage = "Console-Logging bereits beim Erstellen der Engine aktivieren")]
    public SwitchParameter EnableConsoleLogging { get; set; }

    /// <summary>
    /// Optional: PS-Logger (QueueAzureApiObserver) bereits beim Erstellen der Engine aktivieren.
    /// </summary>
    [Parameter(HelpMessage = "PSLogger (QueueAzureApiObserver) bereits beim Erstellen der Engine aktivieren")]
    public SwitchParameter EnablePsLogger { get; set; }

    /// <summary>
    /// Optional: File-Logging (FileAzureApiObserver) bereits beim Erstellen der Engine aktivieren.
    /// </summary>
    [Parameter(HelpMessage = "File-Logging bereits beim Erstellen der Engine aktivieren")]
    public SwitchParameter EnableFileLogging { get; set; }

    /// <summary>
    /// Pfad für die Log-Datei, z.B. <c>C:\Logs\AzureApiEngine.log</c>, wenn
    /// <see cref="EnableFileLogging"/> gesetzt ist.
    /// </summary>
    [Parameter(HelpMessage = "Pfad für Log-Datei beim Erstellen (z.B. C:\\Logs\\AzureApiEngine.log)")]
    public string? LogFilePath { get; set; }

    /// <summary>
    /// Maximale Dateigröße in Bytes vor Rolling für File-Logging beim Erstellen
    /// (Default: 10 MB). 0 oder kleiner bedeutet: kein Rolling.
    /// </summary>
    [Parameter(HelpMessage = "Maximale Dateigröße in Bytes vor Rolling (default: 10MB, 0=kein Rolling)")]
    public long LogFileMaxBytes { get; set; } = 10L * 1024 * 1024;

    /// <summary>
    /// Anzahl Rolling-Dateien für File-Logging beim Erstellen (Default: 5).
    /// </summary>
    [Parameter(HelpMessage = "Anzahl Rolling-Dateien für File-Logging (default: 5)")]
    public int LogFileMaxRolls { get; set; } = 5;

    /// <summary>
    /// Optionaler Minimal-Loglevel beim Erstellen:
    /// Trace, Debug, Information, Warning, Error, Critical oder None.
    /// Default: Information.
    /// </summary>
    [Parameter(Mandatory = false)]
    [ValidateSet("Trace", "Debug", "Information", "Warning", "Error", "Critical", "None", IgnoreCase = true)]
    public string LogLevel { get; set; } = "Information";

    // -------------------------
    // Interner Identity-Config-Cache
    // -------------------------

    private AzureApiIdentityConfig? _identityConfig;

    /// <summary>
    /// Lädt die IdentityConfig, falls der Parameter gesetzt wurde.
    /// Unterstützt sowohl string (Pfad) als auch AzureApiIdentityConfig-Objekte.
    /// </summary>
    private void LoadIdentityConfigIfRequested()
    {
        if (IdentityConfig is null)
            return;

        if (IdentityConfig is AzureApiIdentityConfig cfg)
        {
            _identityConfig = cfg;
            return;
        }

        if (IdentityConfig is string path)
        {
            var assemblyDir = Path.GetDirectoryName(typeof(NewAzureApiEngineCommand).Assembly.Location)
                                ?? Directory.GetCurrentDirectory();

            var fullPath = Path.IsPathRooted(path)
                ? path
                : Path.Combine(assemblyDir, path);
            if (!File.Exists(fullPath))
                throw new FileNotFoundException($"Identity config file not found: {fullPath}", fullPath);

            var json = File.ReadAllText(fullPath);
            var options = new JsonSerializerOptions
            {
                PropertyNameCaseInsensitive = true,
                ReadCommentHandling         = JsonCommentHandling.Skip,
                AllowTrailingCommas         = true
            };

            _identityConfig = JsonSerializer.Deserialize<AzureApiIdentityConfig>(json, options)
                             ?? throw new InvalidOperationException(
                                 $"File '{fullPath}' did not contain a valid AzureApiIdentityConfig JSON.");
            return;
        }

        // Fallback: Versuch, per JsonSerializer zu parsen (z.B. PS-CustomObject mit passenden Properties)
        try
        {
            var json = JsonSerializer.Serialize(IdentityConfig);
            var options = new JsonSerializerOptions
            {
                PropertyNameCaseInsensitive = true
            };
            _identityConfig = JsonSerializer.Deserialize<AzureApiIdentityConfig>(json, options);
        }
        catch
        {
            // Wenn das nicht klappt, lieber hart fehlschlagen, statt eine stille Fehlkonfiguration zu erzeugen.
            throw new InvalidOperationException(
                "IdentityConfig must be either a string (path) or an AzureApiIdentityConfig-compatible object.");
        }
    }

    /// <summary>
    /// Konvertiert StorageTableConfig (PSObject) oder IdentityConfig.StorageTable
    /// in eine typisierte <see cref="StorageTableConfig"/>-Instanz.
    /// Expliziter StorageTableConfig-Parameter hat Vorrang vor IdentityConfig.StorageTable.
    /// </summary>
    private StorageTableConfig? BuildStorageTableConfig()
    {
        if (StorageTableConfig is null)
        {
            return _identityConfig?.StorageTable;
        }

        PSObject pso = StorageTableConfig is PSObject existingPso
            ? existingPso
            : PSObject.AsPSObject(StorageTableConfig);

        bool HasProp(string name)
            => pso.Properties[name] is not null && pso.Properties[name].Value is not null;

        if (!HasProp("configTenantId") ||
            !HasProp("clientId") ||
            !HasProp("certThumb") ||
            !HasProp("storageAccountName") ||
            !HasProp("tableName"))
        {
            throw new InvalidOperationException(
                "StorageTableConfig must contain properties " +
                "configTenantId, clientId, certThumb, storageAccountName and tableName. " +
                "If you use ConvertFrom-Json, ensure your JSON uses these exact property names.");
        }

        try
        {
            var cfg = new StorageTableConfig
            {
                ConfigTenantId     = Guid.Parse((string)pso.Properties["configTenantId"].Value),
                ClientId           = Guid.Parse((string)pso.Properties["clientId"].Value),
                CertThumb          = (string)pso.Properties["certThumb"].Value,
                StorageAccountName = (string)pso.Properties["storageAccountName"].Value,
                TableName          = (string)pso.Properties["tableName"].Value
            };

            cfg.Validate();
            return cfg;
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException(
                "Failed to parse StorageTableConfig. Ensure it contains properties " +
                "configTenantId, clientId, certThumb, storageAccountName, tableName with valid values.",
                ex);
        }
    }

    /// <summary>
    /// Übernimmt Standardwerte aus der IdentityConfig, sofern diese nicht
    /// explizit als Cmdlet-Parameter gesetzt wurden:
    /// - StorageTableConfig,
    /// - DefaultServicePrincipalName / DefaultServicePrincipalClientId,
    /// - EnableTenantDiscoveryFallback.
    /// </summary>
    private void ApplyIdentityDefaultsFromConfig(
        ref StorageTableConfig? storageConfig,
        ref string? spName,
        ref Guid? spClientId,
        ref bool enableTenantDiscovery)
    {
        if (_identityConfig is null)
            return;

        storageConfig ??= _identityConfig.StorageTable;

        if (spName == null && !spClientId.HasValue)
        {
            spName     = _identityConfig.DefaultServicePrincipalName;
            spClientId = _identityConfig.DefaultServicePrincipalClientId;
        }

        if (!EnableTenantDiscoveryFallback.IsPresent)
        {
            enableTenantDiscovery = _identityConfig.EnableTenantDiscoveryFallback;
        }
    }

    /// <summary>
    /// Erstellt einen Basis-Observer (Console/Queue/File) mit Loglevel-Filter,
    /// basierend auf den Cmdlet-Parametern <see cref="EnableConsoleLogging"/>,
    /// <see cref="EnablePsLogger"/>, <see cref="EnableFileLogging"/> und
    /// <see cref="LogLevel"/>. Relative LogFilePath-Werte werden relativ zum
    /// Ordner der AzureApiEngine-Assembly aufgelöst.
    /// </summary>
    private IAzureApiObserver? CreateBaseObserver()
    {
        AzureApiLogLevel minLevel = LogLevel.ToLowerInvariant() switch
        {
            "trace"       => AzureApiLogLevel.Trace,
            "debug"       => AzureApiLogLevel.Debug,
            "information" => AzureApiLogLevel.Information,
            "warning"     => AzureApiLogLevel.Warning,
            "error"       => AzureApiLogLevel.Error,
            "critical"    => AzureApiLogLevel.Critical,
            "none"        => AzureApiLogLevel.None,
            _             => AzureApiLogLevel.Information
        };

        if (minLevel == AzureApiLogLevel.None ||
            (!EnableConsoleLogging.IsPresent && !EnablePsLogger.IsPresent && !EnableFileLogging.IsPresent))
        {
            return null;
        }

        var observers = new System.Collections.Generic.List<IAzureApiObserver>();

        if (EnableConsoleLogging.IsPresent)
        {
            observers.Add(new ConsoleAzureApiObserver());
        }

        if (EnablePsLogger.IsPresent)
        {
            observers.Add(new QueueAzureApiObserver());
        }

        if (EnableFileLogging.IsPresent)
        {
            if (string.IsNullOrWhiteSpace(LogFilePath))
            {
                throw new PSArgumentException(
                    "-LogFilePath must be specified when -EnableFileLogging is used.",
                    nameof(LogFilePath));
            }

            // Basisverzeichnis: Ordner der AzureApiEngine-Assembly
            var assemblyLocation = Assembly.GetAssembly(typeof(NewAzureApiEngineCommand))?.Location;
            var assemblyDir      = !string.IsNullOrWhiteSpace(assemblyLocation)
                ? Path.GetDirectoryName(assemblyLocation)
                : Directory.GetCurrentDirectory();

            string fullPath = Path.IsPathRooted(LogFilePath!)
                ? LogFilePath!
                : Path.Combine(assemblyDir!, LogFilePath!);

            observers.Add(new FileAzureApiObserver(
                fullPath,
                maxBytes: LogFileMaxBytes,
                maxRolls: LogFileMaxRolls));
        }

        if (observers.Count == 0)
            return null;

        IAzureApiObserver baseObserver = observers.Count == 1
            ? observers[0]
            : new CompositeAzureApiObserver(observers.ToArray());

        return new LogLevelAzureApiObserver(baseObserver, minLevel);
    }

    /// <summary>
    /// Hauptlogik des Cmdlets: baut AzureApiEngineOptions, wendet Identity-Config,
    /// StorageTableConfig und Logging-Parameter an und erzeugt eine neue Engine.
    /// </summary>
    protected override void ProcessRecord()
    {
        LoadIdentityConfigIfRequested();

        var baseOptions = Profile.HasValue
            ? AzureApiEngineOptions.ForProfile(Profile.Value)
            : AzureApiEngineOptions.ForProfile(AzureApiEngineProfile.Default);

        AzureApiRetryPolicyConfig effectivePolicy;

        if (ParameterSetName == "PolicyConfig")
        {
            effectivePolicy = RetryPolicyConfig ?? new AzureApiRetryPolicyConfig();
        }
        else
        {
            effectivePolicy = baseOptions.RetryPolicyConfig ?? new AzureApiRetryPolicyConfig
            {
                DefaultMaxAttempts     = 5,
                DefaultMinDelaySeconds = 0
            };

            effectivePolicy.DefaultMaxAttempts = RetryCount;

            if (RetryDelaySeconds.HasValue)
                effectivePolicy.DefaultMinDelaySeconds = RetryDelaySeconds.Value;
        }

        var defaultResultBodyType = ResultBodyType.ToLowerInvariant() switch
        {
            "json"   => AzureApiResultBodyType.Json,
            "object" => AzureApiResultBodyType.Object,
            _        => AzureApiResultBodyType.Object
        };

        var flattenMode = ValueFlattening.ToLowerInvariant() switch
        {
            "noflatten" => ValueFlatteningMode.NoFlatten,
            _           => ValueFlatteningMode.Flatten
        };

        var pagingModeEnum = PagingMode.ToLowerInvariant() switch
        {
            "manual" => global::AzureApiEngine.PagingMode.Manual,
            _        => global::AzureApiEngine.PagingMode.Auto
        };

        var storageConfig = BuildStorageTableConfig();

        string? spName     = DefaultServicePrincipalName;
        Guid?   spClientId = DefaultServicePrincipalClientId;
        bool enableTenantDiscovery = EnableTenantDiscoveryFallback.IsPresent;

        ApplyIdentityDefaultsFromConfig(ref storageConfig, ref spName, ref spClientId, ref enableTenantDiscovery);

        var options = new AzureApiEngineOptions
        {
            Concurrency                    = Concurrency,
            MaxQueueSize                   = MaxQueueSize,
            RequestTimeout                 = baseOptions.RequestTimeout,

            DefaultResultBodyType          = defaultResultBodyType,
            ValueFlattening                = flattenMode,
            PagingMode                     = pagingModeEnum,

            ThrottleStrongThresholdSeconds = baseOptions.ThrottleStrongThresholdSeconds,
            UseFullErrorSummaryParsing     = FullErrorSummary.IsPresent,
            EnableGraphBatch               = !DisableBatch.IsPresent && baseOptions.EnableGraphBatch,
            DetailedStatus                 = DetailedStatus.IsPresent,
            RetryPolicyConfig              = effectivePolicy,
            PipelineBuilder                = baseOptions.PipelineBuilder,

            StorageTableConfig              = storageConfig,
            DefaultServicePrincipalName     = spName,
            DefaultServicePrincipalClientId = spClientId,
            EnableTenantDiscoveryFallback   = enableTenantDiscovery
        };

        var baseObserver = CreateBaseObserver();
        var msalProvider = new MultiTenantMsalProvider(baseObserver);

        // Direkte TenantRegistrations aus IdentityConfig übernehmen (optional)
        if (_identityConfig?.TenantRegistrations is { Count: > 0 })
        {
            foreach (var reg in _identityConfig.TenantRegistrations)
            {
                if (string.IsNullOrWhiteSpace(reg.TenantId) ||
                    string.IsNullOrWhiteSpace(reg.ClientId) ||
                    string.IsNullOrWhiteSpace(reg.Credential))
                {
                    baseObserver?.Warn(
                        AzureApiLogEventKind.Identity,
                        $"Tenant registration skipped because required fields are missing (TenantId='{reg.TenantId}', ClientId='{reg.ClientId}').",
                        subSource: "NewAzureApiEngineCommand");
                    continue;
                }

                var scopeKind = reg.ApiResourceScope.ToLowerInvariant() switch
                {
                    "graph"    => ApiResourceScope.Graph,
                    "arm"      => ApiResourceScope.Arm,
                    "keyvault" => ApiResourceScope.KeyVault,
                    "storage"  => ApiResourceScope.Storage,
                    _          => ApiResourceScope.Default
                };

                try
                {
                    if (string.Equals(reg.CredentialType, "Certificate", StringComparison.OrdinalIgnoreCase))
                    {
                        var thumb = reg.Credential.Trim();

                        using var store = new System.Security.Cryptography.X509Certificates.X509Store(
                            System.Security.Cryptography.X509Certificates.StoreName.My,
                            System.Security.Cryptography.X509Certificates.StoreLocation.CurrentUser);

                        store.Open(System.Security.Cryptography.X509Certificates.OpenFlags.ReadOnly);

                        var certs = store.Certificates.Find(
                            System.Security.Cryptography.X509Certificates.X509FindType.FindByThumbprint,
                            thumb,
                            validOnly: false);

                        if (certs.Count == 0)
                        {
                            baseObserver?.Warn(
                                AzureApiLogEventKind.Identity,
                                $"Tenant registration skipped because no certificate with thumbprint [{thumb}] was found in CurrentUser\\My.",
                                subSource: "NewAzureApiEngineCommand",
                                tenantId: reg.TenantId);
                            continue;
                        }

                        var cert = certs[0];
                        msalProvider.RegisterTenantWithCertificate(reg.TenantId, reg.ClientId, cert, scopeKind);
                    }
                    else
                    {
                        msalProvider.RegisterTenantWithClientSecret(reg.TenantId, reg.ClientId, reg.Credential, scopeKind);
                    }
                }
                catch (Exception ex)
                {
                    baseObserver?.Warn(
                        AzureApiLogEventKind.Identity,
                        $"Tenant registration failed (ClientId={reg.ClientId}). Reason={ex.Message}",
                        subSource: "NewAzureApiEngineCommand",
                        tenantId: reg.TenantId);
                }
            }
        }

        var engine = new AzureApiEngine(options, msalProvider, baseObserver);

        WriteObject(engine);
    }
}