using System;
using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Enqueued einen Root-Request in die Engine und liefert wahlweise:
/// <list type="bullet">
///   <item><description>
///     ohne <c>-PassThru</c>: die <see cref="RequestHandle.ParentRequestId"/> als String
///     (kompatibel zum v1-Muster von <c>Add-GraphRequest</c>, geeignet für einfache
///     Id-basierte Workflows in Kombination mit <c>Get-AzureApiResult</c>).
///   </description></item>
///   <item><description>
///     mit <c>-PassThru</c>: ein <see cref="RequestHandle"/>-Objekt, das alle zugehörigen
///     Ergebnisse (Root + Paging + Retries) kapselt und u. a. durch
///     <c>Wait-AzureApiResult</c> genutzt werden kann.
///   </description></item>
/// </list>
/// Zusätzlich können Service-Principal-Informationen (Name oder ClientId) pro Request
/// angegeben werden.
/// </summary>
/// <remarks>
/// <para>
/// Es stehen zwei Konfigurationsmodi für Retry zur Verfügung:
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
/// Zusätzlich gibt es zwei Varianten hinsichtlich der Ausgabe:
/// </para>
/// <list type="bullet">
///   <item><description>
///     ohne <c>-PassThru</c> (ParameterSets <b>DefaultConfig</b> / <b>PolicyConfig</b>):
///     es wird die ParentRequestId als String zurückgegeben, und die Ergebnisse
///     landen in der globalen Result-Queue (lesbar z. B. über <c>Get-AzureApiResult</c>).
///   </description></item>
///   <item><description>
///     mit <c>-PassThru</c> (ParameterSets <b>DefaultConfigWithHandle</b> /
///     <b>PolicyConfigWithHandle</b>): es wird ein <see cref="RequestHandle"/>
///     zurückgegeben. Standardmäßig werden Ergebnisse in diesem Modus nur über den
///     Handle bereitgestellt (die globale Result-Queue wird nicht genutzt),
///     kann aber über <c>-UseGlobalResults</c> überschrieben werden.
///   </description></item>
/// </list>
/// <para>
/// Damit ergeben sich vier ParameterSets:
/// </para>
/// <list type="bullet">
///   <item><description><b>DefaultConfig</b> – ohne <c>-PassThru</c>, einfache Retry-Overrides, Ausgabe: ParentRequestId (string).</description></item>
///   <item><description><b>PolicyConfig</b> – ohne <c>-PassThru</c>, eigene RetryPolicyConfig, Ausgabe: ParentRequestId (string).</description></item>
///   <item><description><b>DefaultConfigWithHandle</b> – mit <c>-PassThru</c>, einfache Retry-Overrides, Ausgabe: RequestHandle.</description></item>
///   <item><description><b>PolicyConfigWithHandle</b> – mit <c>-PassThru</c>, eigene RetryPolicyConfig, Ausgabe: RequestHandle.</description></item>
/// </list>
/// </remarks>
[Cmdlet(VerbsCommon.Add, "AzureApiRequest", DefaultParameterSetName = "DefaultConfig")]
[OutputType(typeof(string), ParameterSetName = new[] { "DefaultConfig", "PolicyConfig" })]
[OutputType(typeof(RequestHandle), ParameterSetName = new[] { "DefaultConfigWithHandle", "PolicyConfigWithHandle" })]
public sealed class AddAzureApiRequestCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>Engine, in der der Request enqueued werden soll.</summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>Tenant, für den der Request ausgeführt werden soll (GUID, Domain oder Name).</summary>
    [Parameter(Mandatory = true, ValueFromPipelineByPropertyName = true)]
    [ValidateNotNullOrEmpty]
    public string TenantId { get; set; } = null!;

    /// <summary>Vollständige Ziel-URL (Graph oder ARM).</summary>
    [Parameter(Mandatory = true, ValueFromPipelineByPropertyName = true)]
    [ValidateNotNullOrEmpty]
    public string Url { get; set; } = null!;

    /// <summary>HTTP-Methode (GET, POST, PUT, PATCH, DELETE).</summary>
    [Parameter]
    [ValidateSet("GET", "POST", "PUT", "PATCH", "DELETE", "MERGE", IgnoreCase = true)]
    public string Method { get; set; } = "GET";

    /// <summary>Request-Body (Hashtable oder PSObject).</summary>
    [Parameter(HelpMessage = "Request-Body (Hashtable oder PSObject)")]
    public object? Body { get; set; }

    /// <summary>
    /// Zusätzliche HTTP-Header (Name→Wert), z. B. für If-Match bei Storage-MERGE.
    /// </summary>
    [Parameter(HelpMessage = "Zusätzliche HTTP-Header als Hashtable (Name=, Wert=)")]
    public System.Collections.IDictionary? Headers { get; set; }

    /// <summary>Deaktiviert den Graph-Batch-Modus für diesen Request.</summary>
    [Parameter(HelpMessage = "Graph-Batching für diesen Request deaktivieren")]
    public SwitchParameter NoBatch { get; set; }

    /// <summary>
    /// Überschreibt die globale maximale Retry-Anzahl nur für diesen Request,
    /// wenn eines der ParameterSets "DefaultConfig" oder "DefaultConfigWithHandle"
    /// verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Retry-Anzahl nur für diesen Request überschreiben")]
    [Parameter(ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "Retry-Anzahl nur für diesen Request überschreiben")]
    [ValidateRange(1, 20)]
    public int? RetryCount { get; set; }

    /// <summary>
    /// Mindestdelay (Sekunden) zwischen Retry-Versuchen nur für diesen Request,
    /// wenn eines der ParameterSets "DefaultConfig" oder "DefaultConfigWithHandle"
    /// verwendet wird.
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfig",
               HelpMessage = "Mindestdelay (Sekunden) zwischen Retries nur für diesen Request")]
    [Parameter(ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "Mindestdelay (Sekunden) zwischen Retries nur für diesen Request")]
    [ValidateRange(0, 600)]
    public int? RetryDelaySeconds { get; set; }

    /// <summary>
    /// Request-spezifische Retry-Policy-Konfiguration (PolicyConfig).
    /// Pflicht in den ParameterSets "PolicyConfig" und "PolicyConfigWithHandle".
    /// </summary>
    [Parameter(ParameterSetName = "PolicyConfig",
               Mandatory = true,
               HelpMessage = "Retry-Policy-Konfiguration für diesen Request (AzureApiRetryPolicyConfig)")]
    [Parameter(ParameterSetName = "PolicyConfigWithHandle",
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
    [Parameter(ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "Request-spezifischer ServicePrincipalName (exclusive zu -ServicePrincipalClientId)")]
    [Parameter(ParameterSetName = "PolicyConfigWithHandle",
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
    [Parameter(ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "Request-spezifische ClientId (exclusive zu -ServicePrincipalName)")]
    [Parameter(ParameterSetName = "PolicyConfigWithHandle",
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
    /// Wenn gesetzt (ParameterSets "DefaultConfigWithHandle" und "PolicyConfigWithHandle"),
    /// gibt das Cmdlet ein <see cref="RequestHandle"/> zurück, mit dem alle zugehörigen
    /// Ergebnisse (inkl. Paging und Retries) verwaltet werden können.
    /// </summary>
    [Parameter(Mandatory = true, ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "RequestHandle ausgeben")]
    [Parameter(Mandatory = true, ParameterSetName = "PolicyConfigWithHandle",
               HelpMessage = "RequestHandle ausgeben")]
    public SwitchParameter PassThru { get; set; }

    /// <summary>
    /// Steuert im PassThru-Szenario, ob Ergebnisse zusätzlich
    /// in der globalen Result-Queue verfügbar sein sollen.
    /// Gilt nur in den ParameterSets mit <c>-PassThru</c>.
    /// Standard: wenn nicht gesetzt, werden Ergebnisse ausschließlich
    /// über den Handle bereitgestellt (keine globale Result-Queue).
    /// </summary>
    [Parameter(ParameterSetName = "DefaultConfigWithHandle",
               HelpMessage = "Im PassThru-Szenario Ergebnisse zusätzlich in der globalen Result-Queue verfügbar machen (Default: false)")]
    [Parameter(ParameterSetName = "PolicyConfigWithHandle",
               HelpMessage = "Im PassThru-Szenario Ergebnisse zusätzlich in der globalen Result-Queue verfügbar machen (Default: false)")]
    public SwitchParameter UseGlobalResults { get; set; }

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Enqueued den Request und gibt entweder die ParentRequestId (ohne PassThru)
    /// oder ein <see cref="RequestHandle"/> (mit PassThru) zurück.
    /// </summary>
    protected override void ProcessRecord()
    {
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

        var opts = new AzureApiRequestOptions
        {
            TenantId                  = effectiveTenantKey,
            Url                       = Url,
            Method                    = Method,
            Body                      = Body,
            UseBatch                  = !NoBatch.IsPresent,
            Headers                   = headerDict ?? new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
            RetryCountOverride        = (ParameterSetName == "DefaultConfig" || ParameterSetName == "DefaultConfigWithHandle") ? RetryCount : null,
            RetryDelaySecondsOverride = (ParameterSetName == "DefaultConfig" || ParameterSetName == "DefaultConfigWithHandle") ? RetryDelaySeconds : null,
            Priority                  = Priority,
            RetryPolicyConfig         = (ParameterSetName == "PolicyConfig" || ParameterSetName == "PolicyConfigWithHandle") ? RetryPolicyConfig : null,
            ResultBodyType            = perRequestBodyType,
            ServicePrincipalName      = ServicePrincipalName,
            ServicePrincipalClientId  = ServicePrincipalClientId,
            ValueFlattening           = flattenOverride,
            PagingMode                = pagingOverride
        };

        // SkipGlobalResultQueue:
        // - ohne PassThru: false → Ergebnisse auch in globaler Result-Queue.
        // - mit PassThru:
        //     * ohne UseGlobalResults → true  (nur Handle, keine globale Queue).
        //     * mit  UseGlobalResults → false (Handle + globale Queue).
        bool skipGlobalResultQueue;
        if (!PassThru.IsPresent)
        {
            skipGlobalResultQueue = false;
        }
        else
        {
            var useGlobal = UseGlobalResults.IsPresent ? (bool)UseGlobalResults : false;
            skipGlobalResultQueue = !useGlobal;
        }

        var handle = Engine.EnqueueRoot(
            opts,
            skipGlobalResultQueue: skipGlobalResultQueue,
            ct: _cts.Token);

        if (PassThru.IsPresent)
        {
            // Handle-Modus: RequestHandle ausgeben.
            WriteObject(handle);
        }
        else
        {
            // Id-basierter Modus: nur ParentRequestId ausgeben.
            WriteObject(handle.ParentRequestId);
        }
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}