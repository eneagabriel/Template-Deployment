using System;
using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Führt einen einzelnen Azure-API-Request synchron über die <see cref="AzureApiEngine"/> aus
/// und gibt die zugehörigen Ergebnisse direkt zurück.
/// </summary>
/// <remarks>
/// <para>
/// Dieses Cmdlet entspricht konzeptionell einem „synchronen“ Pendant zu
/// <c>Add-AzureApiRequest</c> + <c>Wait-AzureApiResult</c>, ähnlich
/// <c>Invoke-RestMethod</c> im Vergleich zu asynchronen Pipelines.
/// </para>
/// <para>
/// Im Gegensatz zu <c>Add-AzureApiRequest</c> werden die Ergebnisse des Requests
/// <b>nicht</b> in der globalen Result-Queue der Engine abgelegt, sondern ausschließlich
/// über einen internen <see cref="RequestHandle"/> gesammelt und nach Abschluss
/// direkt zurückgegeben. Dadurch werden bestehende Workflows, die die globale
/// Queue nutzen (<c>Get-AzureApiResult</c>), nicht beeinflusst.
/// </para>
/// <para>
/// Funktionsweise:
/// </para>
/// <list type="number">
///   <item><description>
///     Es werden zunächst Tenant-Input, Header, Paging-, Retry- und Identity-Overrides
///     in ein <see cref="AzureApiRequestOptions"/>-Objekt übersetzt (analog zu
///     <see cref="AddAzureApiRequestCommand"/>).
///   </description></item>
///   <item><description>
///     Anschließend wird ein Root-Request mit <see cref="AzureApiEngine.EnqueueRoot(AzureApiRequestOptions,bool,System.Threading.CancellationToken)"/>
///     enqueued, wobei <c>skipGlobalResultQueue = true</c> verwendet wird, damit
///     Ergebnisse nur über den <see cref="RequestHandle"/> bereitgestellt werden.
///   </description></item>
///   <item><description>
///     Über <see cref="RequestHandle.WaitForCompletionAsync(System.Threading.CancellationToken)"/>
///     wird synchron (blockierend) auf die vollständige Abarbeitung der Request-Gruppe
///     gewartet. Dieser Schritt respektiert sowohl das Cmdlet-Stop-Signal
///     (<c>Ctrl+C</c> / Pipeline-Abbruch) als auch den konfigurierten
///     <see cref="TimeoutSeconds"/>-Wert.
///   </description></item>
///   <item><description>
///     Zum Abschluss werden alle zugehörigen <see cref="AzureApiResult"/>-Instanzen
///     in der Reihenfolge ihres Abschlusses in den Pipeline-Output geschrieben.
///   </description></item>
/// </list>
/// <para>
/// Wie bei <c>Add-AzureApiRequest</c> stehen zwei Konfigurationsmodi für Retry
/// zur Verfügung:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>DefaultConfig</b> – nutzt die globale Retry-Konfiguration der Engine,
///     mit einfachen Overrides <c>-RetryCount</c> und <c>-RetryDelaySeconds</c>.
///   </description></item>
///   <item><description>
///     <b>PolicyConfig</b> – erlaubt eine vollständig eigene
///     <see cref="AzureApiRetryPolicyConfig"/> pro Request über
///     <c>-RetryPolicyConfig</c>.
///   </description></item>
/// </list>
/// <para>
/// Zusätzlich können pro Request Paging-Modus, Service-Principal-Identität,
/// Ausgabeform des Response-Bodys und Value-Flattening überschrieben werden.
/// </para>
/// </remarks>
/// <example>
///   <code>
///   # Einfacher GET-Request gegen Graph, Ergebnis als AzureApiResult-Objekte
///   Invoke-AzureApiRequest -Engine $engine -TenantId "contoso.com" -Url "https://graph.microsoft.com/v1.0/users"
///
///   # POST mit Body (Hashtable), globale Engine-Retrys, Body als Objekte
///   Invoke-AzureApiRequest -Engine $engine -TenantId $tenant -Url "https://graph.microsoft.com/v1.0/users" -Method POST -Body @{
///       displayName = "Demo User"
///       mailNickname = "demo.user"
///       userPrincipalName = "demo.user@contoso.com"
///       accountEnabled = $true
///   }
///
///   # Request mit eigener RetryPolicyConfig (PolicyConfig-Set)
///   $policy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
///   $policy.DefaultMaxAttempts = 3
///   Invoke-AzureApiRequest -Engine $engine -TenantId $tenant -Url "https://graph.microsoft.com/v1.0/users" -RetryPolicyConfig $policy
///
///   # Body nur als Raw-JSON und ohne Auto-Paging
///   Invoke-AzureApiRequest -Engine $engine -TenantId $tenant -Url "https://graph.microsoft.com/v1.0/auditLogs/signIns" -ResultBodyType Json -PagingMode Manual
///   </code>
/// </example>
[Cmdlet(VerbsLifecycle.Invoke, "AzureApiRequest", DefaultParameterSetName = "DefaultConfig")]
[OutputType(typeof(AzureApiResult))]
public sealed class InvokeAzureApiRequestCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>
    /// Engine, über die der Request synchron ausgeführt werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Tenant, für den der Request ausgeführt werden soll (GUID, Domain oder Name).
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipelineByPropertyName = true)]
    [ValidateNotNullOrEmpty]
    public string TenantId { get; set; } = null!;

    /// <summary>
    /// Vollständige Ziel-URL (Graph, ARM, KeyVault, Storage, ...).
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipelineByPropertyName = true)]
    [ValidateNotNullOrEmpty]
    public string Url { get; set; } = null!;

    /// <summary>
    /// HTTP-Methode (GET, POST, PUT, PATCH, DELETE, MERGE).
    /// </summary>
    [Parameter(HelpMessage = "HTTP-Methode (GET, POST, PUT, PATCH, DELETE, MERGE)")]
    [ValidateSet("GET", "POST", "PUT", "PATCH", "DELETE", "MERGE", IgnoreCase = true)]
    public string Method { get; set; } = "GET";

    /// <summary>
    /// Request-Body (Hashtable oder PSObject).
    /// </summary>
    [Parameter(HelpMessage = "Request-Body (Hashtable oder PSObject)")]
    public object? Body { get; set; }

    /// <summary>
    /// Zusätzliche HTTP-Header (Name→Wert), z. B. für If-Match bei Storage-MERGE.
    /// </summary>
    [Parameter(HelpMessage = "Zusätzliche HTTP-Header als Hashtable (Name=, Wert=)")]
    public System.Collections.IDictionary? Headers { get; set; }

    /// <summary>
    /// Überschreibt die globale maximale Retry-Anzahl nur für diesen Request,
    /// wenn das ParameterSet "DefaultConfig" verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Retry-Anzahl nur für diesen Request überschreiben")]
    [ValidateRange(1, 20)]
    public int? RetryCount { get; set; }

    /// <summary>
    /// Mindestdelay (Sekunden) zwischen Retry-Versuchen nur für diesen Request,
    /// wenn das ParameterSet "DefaultConfig" verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Mindestdelay (Sekunden) zwischen Retries nur für diesen Request")]
    [ValidateRange(0, 600)]
    public int? RetryDelaySeconds { get; set; }

    /// <summary>
    /// Request-spezifische Retry-Policy-Konfiguration (PolicyConfig).
    /// Pflicht im ParameterSet "PolicyConfig".
    /// </summary>
    [Parameter(ParameterSetName = "PolicyConfig",
               Mandatory = true,
               HelpMessage = "Retry-Policy-Konfiguration für diesen Request (AzureApiRetryPolicyConfig)")]
    public AzureApiRetryPolicyConfig? RetryPolicyConfig { get; set; }

    /// <summary>
    /// Steuert den Paging-Modus für diesen Request: Auto (NextLinks automatisch folgen)
    /// oder Manual (kein automatisches Paging). Überschreibt den globalen PagingMode
    /// der Engine für diesen Request.
    /// </summary>
    [Parameter(HelpMessage = "Paging-Modus für diesen Request: Auto (Default) oder Manual (kein Auto-Paging)")]
    [ValidateSet("Auto", "Manual", IgnoreCase = true)]
    public string? PagingMode { get; set; }

    /// <summary>
    /// Optionaler Prioritätswert für diesen Request.
    /// Kleinere Werte bedeuten höhere Priorität. Standard ist 0.
    /// </summary>
    [Parameter(HelpMessage = "Priorität des Requests (kleiner = höher, default: 0)")]
    [ValidateRange(-10, 10)]
    public int Priority { get; set; } = 0;

    /// <summary>
    /// Ausgabeform des Response-Bodys für diesen Request:
    /// Json (string) oder Object (deserialisiert).
    /// Überschreibt den globalen Standard der Engine.
    /// </summary>
    [Parameter(HelpMessage = "Ausgabeform des Response-Bodys für diesen Request: Json oder Object (überschreibt globalen Engine-Standard)")]
    [ValidateSet("Json", "Object", IgnoreCase = true)]
    public string? ResultBodyType { get; set; }

    /// <summary>
    /// Optionaler ServicePrincipalName für diesen Request.
    /// Exklusiv zu <see cref="ServicePrincipalClientId"/>.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Request-spezifischer ServicePrincipalName (exclusive zu -ServicePrincipalClientId)")]
    [Parameter(ParameterSetName = "PolicyConfig",
               HelpMessage = "Request-spezifischer ServicePrincipalName (exclusive zu -ServicePrincipalClientId)")]
    public string? ServicePrincipalName { get; set; }

    /// <summary>
    /// Optionale ClientId (AppId) eines Service Principals für diesen Request.
    /// Exklusiv zu <see cref="ServicePrincipalName"/>.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Request-spezifische ClientId (exclusive zu -ServicePrincipalName)")]
    [Parameter(ParameterSetName = "PolicyConfig",
               HelpMessage = "Request-spezifische ClientId (exclusive zu -ServicePrincipalName)")]
    public Guid? ServicePrincipalClientId { get; set; }

    /// <summary>
    /// Optionales Override für das Flattening der "value"-Property im Response-Body
    /// dieses Requests. Wenn nicht angegeben, gilt der globale Engine-Standard.
    /// </summary>
    [Parameter(HelpMessage = "Flattening-Modus für 'value'-Property: Flatten oder NoFlatten (überschreibt globale Engine-Einstellung)")]
    [ValidateSet("Flatten", "NoFlatten", IgnoreCase = true)]
    public string? ValueFlattening { get; set; }

    /// <summary>
    /// Timeout (Sekunden) für den gesamten synchronen Request
    /// (inkl. Paging und Retries). Standard: 300 Sekunden.
    /// Wird dieser Timeout überschritten, wird der Vorgang abgebrochen.
    /// </summary>
    [Parameter(HelpMessage = "Timeout für den gesamten Request (Sekunden, default: 300)")]
    [ValidateRange(1, 3600)]
    public int TimeoutSeconds { get; set; } = 300;

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Baut einen Request aus den Parameterwerten, enqueued ihn in die Engine,
    /// wartet synchron auf Completion und schreibt alle Ergebnisse in den Output.
    /// </summary>
    protected override void ProcessRecord()
    {
        // Konsistenzprüfung für ServicePrincipal-Parameter
        if (!string.IsNullOrWhiteSpace(ServicePrincipalName) &&
            ServicePrincipalClientId.HasValue)
        {
            throw new InvalidOperationException(
                "Only one of ServicePrincipalName or ServicePrincipalClientId may be specified.");
        }

        // TenantInput normalisieren
        var tenantIdentity = Engine.TenantResolver.Resolve(TenantId);
        var effectiveTenantKey = tenantIdentity.TenantId?.ToString("D") ??
                                 tenantIdentity.TenantDomain ??
                                 tenantIdentity.Input;

        // Header-Hashtable in Dictionary<string,string> umwandeln
        var headerDict = default(System.Collections.Generic.Dictionary<string, string>);
        if (Headers is not null)
        {
            headerDict = new System.Collections.Generic.Dictionary<string, string>(
                capacity: Headers.Count,
                comparer: StringComparer.OrdinalIgnoreCase);

            foreach (System.Collections.DictionaryEntry entry in Headers)
            {
                if (entry.Key is null) continue;
                var key   = entry.Key.ToString()!;
                var value = entry.Value?.ToString() ?? string.Empty;
                headerDict[key] = value;
            }
        }

        // Request-spezifische Body-Ausgabeform bestimmen
        AzureApiResultBodyType? perRequestBodyType = ResultBodyType is null
            ? null
            : ResultBodyType.ToLowerInvariant() switch
            {
                "json"   => AzureApiResultBodyType.Json,
                "object" => AzureApiResultBodyType.Object,
                _        => (AzureApiResultBodyType?)null
            };

        // Request-spezifisches ValueFlattening bestimmen
        ValueFlatteningMode? flattenOverride = null;
        if (ValueFlattening is not null)
        {
            var vf = ValueFlattening.ToLowerInvariant();
            flattenOverride = vf switch
            {
                "noflatten" => ValueFlatteningMode.NoFlatten,
                "flatten"   => ValueFlatteningMode.Flatten,
                _           => (ValueFlatteningMode?)null
            };
        }

        // Request-spezifischer Paging-Modus
        global::AzureApiEngine.PagingMode? pagingOverride = null;
        if (!string.IsNullOrWhiteSpace(PagingMode))
        {
            var pm = PagingMode.Trim().ToLowerInvariant();
            pagingOverride = pm switch
            {
                "manual" => global::AzureApiEngine.PagingMode.Manual,
                "auto"   => global::AzureApiEngine.PagingMode.Auto,
                _        => (global::AzureApiEngine.PagingMode?)null
            };
        }

        // AzureApiRequestOptions aus Parametern aufbauen
        var opts = new AzureApiRequestOptions
        {
            TenantId                  = effectiveTenantKey,
            Url                       = Url,
            Method                    = Method,
            Body                      = Body,
            UseBatch                  = false,
            Headers                   = headerDict ?? new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
            RetryCountOverride        = (ParameterSetName == "DefaultConfig") ? RetryCount : null,
            RetryDelaySecondsOverride = (ParameterSetName == "DefaultConfig") ? RetryDelaySeconds : null,
            Priority                  = Priority,
            RetryPolicyConfig         = (ParameterSetName == "PolicyConfig") ? RetryPolicyConfig : null,
            ResultBodyType            = perRequestBodyType,
            ServicePrincipalName      = ServicePrincipalName,
            ServicePrincipalClientId  = ServicePrincipalClientId,
            ValueFlattening           = flattenOverride,
            PagingMode                = pagingOverride
        };

        // Root-Request enqueuen; Ergebnisse nicht in die globale Result-Queue schreiben.
        var handle = Engine.EnqueueRoot(
            opts,
            skipGlobalResultQueue: true,
            ct: _cts.Token);

        // Timeout-Token mit Cmdlet-Cancellation verknüpfen
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(_cts.Token);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(TimeoutSeconds));

        // Auf Completion der gesamten Request-Gruppe warten (Root + Paging + Retries)
        IReadOnlyList<AzureApiResult> results;
        try
        {
            results = handle.WaitForCompletionAsync(timeoutCts.Token)
                            .GetAwaiter()
                            .GetResult();
        }
        catch (OperationCanceledException ex)
        {
            // Unterscheidung: Timeout vs. Benutzerabbruch spielt hier meist keine
            // große Rolle; wir werfen einen terminierenden Fehler.
            ThrowTerminatingError(new ErrorRecord(
                ex,
                "InvokeAzureApiRequestTimeoutOrCanceled",
                ErrorCategory.OperationTimeout,
                Engine));
            return;
        }

        // Alle Ergebnisse in den Output schreiben
        foreach (var r in results)
            WriteObject(r);
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}