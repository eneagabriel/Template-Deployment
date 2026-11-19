using System;
using System.Collections.Generic;

namespace AzureApiEngine;

/// <summary>
/// Beschreibt einen HTTP-Request (z. B. Microsoft Graph oder ARM), der von der Engine ausgeführt wird.
/// Dieses Objekt wird intern von der Engine verwendet und ist nach der Erstellung unveränderlich.
/// <para>
/// Wichtige Begriffe:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>ParentRequestId</b> – identifiziert die übergeordnete Request-Gruppe
///     (Root-Request + alle Folge- und Paging-Requests).
///   </description></item>
///   <item><description>
///     <b>RequestId</b> – identifiziert den <b>logischen</b> Request innerhalb eines Parents.
///     Alle Versuche (Retries), die zu demselben logischen Request gehören, teilen sich dieselbe
///     RequestId. Die Engine darf intern mehrere physische HTTP-Versuche durchführen, erzeugt
///     aber am Ende genau ein <see cref="AzureApiResult"/> pro RequestId.
///   </description></item>
///   <item><description>
///     <b>InternalAttempt</b> – 1-basierter Versuchszähler für diesen logischen Request.
///     Er wird verwendet, um Retry-Politik (MaxAttempts, Backoff) konsequent anzuwenden.
///   </description></item>
/// </list>
/// </summary>
public sealed class AzureApiRequest
{
    /// <summary>Tenant, für den der Request ausgeführt werden soll.</summary>
    public string TenantId { get; init; } = string.Empty;

    /// <summary>Vollständige Ziel-URL.</summary>
    public string Url { get; init; } = string.Empty;

    /// <summary>HTTP-Methode (GET, POST, ...).</summary>
    public string Method { get; init; } = "GET";

    /// <summary>Optionaler Request-Body (Hashtable, PSObject, etc.).</summary>
    public object? Body { get; init; }

    /// <summary>
    /// Steuert, ob der Request in Graph-Batches (für Graph-URLs) berücksichtigt werden darf.
    /// </summary>
    public bool UseBatch { get; init; } = true;

    /// <summary>Zusätzliche HTTP-Header (Name → Wert).</summary>
    public IReadOnlyDictionary<string, string> Headers { get; init; }
        = new Dictionary<string, string>();

    /// <summary>
    /// Optionaler Override für die maximale Anzahl der Retry-Versuche
    /// für diesen Request. Wenn null, wird der Wert aus der effektiven
    /// RetryPolicyConfig (<see cref="AzureApiRetryPolicyConfig.DefaultMaxAttempts"/>
    /// bzw. einer passenden <see cref="StatusCodeRule"/>) verwendet.
    /// </summary>
    public int? RetryCountOverride { get; init; }

    /// <summary>
    /// Optionaler, Request-spezifischer Mindestdelay (Sekunden),
    /// falls kein Retry-After-Header vorliegt. Wenn null, wird
    /// <see cref="AzureApiRetryPolicyConfig.DefaultMinDelaySeconds"/> bzw. ein
    /// regelbasierter Mindestdelay verwendet.
    /// </summary>
    public int? RetryDelaySecondsOverride { get; init; }

    /// <summary>
    /// Priorität des Requests. Kleinere Werte bedeuten höhere Priorität.
    /// Standard ist 0.
    /// </summary>
    public int Priority { get; init; } = 0;

    /// <summary>
    /// Logische RequestId dieses Requests.
    /// <para>
    /// Alle physikalischen HTTP-Versuche (Retries), die zu demselben logischen Request
    /// gehören, teilen sich diese Id. Die Engine garantiert, dass pro RequestId
    /// genau ein finales <see cref="AzureApiResult"/> erzeugt wird.
    /// </para>
    /// </summary>
    public string RequestId { get; }

    /// <summary>
    /// ParentRequestId (Root-Id der Request-Gruppe).
    /// Alle logischen Requests (Root + Folge-/Paging-Requests) teilen sich
    /// dieselbe ParentRequestId.
    /// </summary>
    public string ParentRequestId { get; }

    /// <summary>
    /// Optional: Request-spezifische Retry-Konfiguration.
    /// Wenn gesetzt, überschreibt sie die globale Engine-Config
    /// für diesen Request (z.B. andere MaxAttempts oder StatusCode-Regeln).
    /// </summary>
    public AzureApiRetryPolicyConfig? RetryPolicyConfig { get; init; }

    /// <summary>
    /// Request-spezifische Vorgabe zur Ausgabeform des Response-Bodys (JSON-String oder Objekt).
    /// Wenn null, gilt <see cref="AzureApiEngineOptions.DefaultResultBodyType"/>.
    /// </summary>
    public AzureApiResultBodyType? ResultBodyType { get; init; }

    /// <summary>
    /// Optionaler ServicePrincipalName, der für diesen Request verwendet werden soll.
    /// Wenn gesetzt, übersteuert er den globalen Default-ServicePrincipalName
    /// der Engine. Exklusiv zu <see cref="ServicePrincipalClientId"/>.
    /// </summary>
    public string? ServicePrincipalName { get; init; }

    /// <summary>
    /// Optionale ClientId (AppId) eines Service Principals, der für diesen Request
    /// verwendet werden soll. Wenn gesetzt, übersteuert er den globalen
    /// DefaultServicePrincipalClientId der Engine. Exklusiv zu
    /// <see cref="ServicePrincipalName"/>.
    /// </summary>
    public Guid? ServicePrincipalClientId { get; init; }

    /// <summary>
    /// Optionales Override für das Flattening der "value"-Property im Response-Body.
    /// Wenn gesetzt, überschreibt es die globale Engine-Option <see cref="AzureApiEngineOptions.ValueFlattening"/>
    /// für diesen Request.
    /// </summary>
    public ValueFlatteningMode? ValueFlattening { get; init; }

    /// <summary>
    /// Optionales Override für den Paging-Modus dieses Requests.
    /// Wenn gesetzt, überschreibt es die globale Engine-Option
    /// <see cref="AzureApiEngineOptions.PagingMode"/>.
    /// </summary>
    public PagingMode? PagingMode { get; init; }

    /// <summary>
    /// Interner, 1-basierter Versuchszähler für diesen logischen Request.
    /// <para>
    /// Für den ersten Versuch eines Requests ist <c>InternalAttempt = 1</c>.
    /// Nach jedem geplanten Retry wird eine neue Request-Instanz mit
    /// <c>InternalAttempt = vorheriger Wert + 1</c> erzeugt, die
    /// dieselbe <see cref="RequestId"/> verwendet.
    /// </para>
    /// </summary>
    internal int InternalAttempt { get; init; } = 1;

    /// <summary>
    /// Erstellt einen neuen <see cref="AzureApiRequest"/> und ordnet ihn einer ParentRequestId zu.
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der zugehörigen Request-Gruppe.</param>
    /// <param name="requestId">
    /// Logische RequestId dieses Requests. Wenn null oder leer, wird eine neue
    /// RequestId generiert.
    /// </param>
    public AzureApiRequest(string parentRequestId, string? requestId = null)
    {
        if (string.IsNullOrWhiteSpace(parentRequestId))
            throw new ArgumentException("ParentRequestId must not be null or empty.", nameof(parentRequestId));

        ParentRequestId = parentRequestId;
        RequestId       = string.IsNullOrWhiteSpace(requestId)
            ? Guid.NewGuid().ToString("N")
            : requestId;
    }

    /// <summary>
    /// Erstellt einen Root-Request auf Basis der angegebenen Optionen.
    /// </summary>
    /// <param name="options">Request-Optionen (Tenant, URL, Methode, Header, etc.).</param>
    /// <returns>Ein neuer <see cref="AzureApiRequest"/> mit generierter ParentRequestId.</returns>
    public static AzureApiRequest CreateRoot(AzureApiRequestOptions options)
    {
        if (options is null) throw new ArgumentNullException(nameof(options));

        var parentId = Guid.NewGuid().ToString("N");
        return FromOptions(parentId, options);
    }

    /// <summary>
    /// Erstellt einen Child-Request (z.B. Paging/Folgeoperation) aus den angegebenen Optionen.
    /// <para>
    /// Child-Requests erhalten eine eigene <see cref="RequestId"/> und werden als
    /// eigenständige logische Requests innerhalb derselben ParentRequestId betrachtet,
    /// sofern <see cref="AzureApiRequestOptions.InternalRequestId"/> nicht explizit
    /// gesetzt ist (z.B. bei Retries).
    /// </para>
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    /// <param name="options">Request-Optionen (Tenant, URL, Methode, etc.).</param>
    /// <returns>Ein neuer <see cref="AzureApiRequest"/> mit der angegebenen ParentRequestId.</returns>
    public static AzureApiRequest CreateChild(string parentRequestId, AzureApiRequestOptions options)
    {
        if (string.IsNullOrWhiteSpace(parentRequestId))
            throw new ArgumentException("ParentRequestId must not be null or empty.", nameof(parentRequestId));

        if (options is null) throw new ArgumentNullException(nameof(options));

        return FromOptions(parentRequestId, options);
    }

    /// <summary>
    /// Interne Hilfsmethode: Erzeugt ein Request-Objekt aus Optionen und einer ParentRequestId.
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    /// <param name="options">Request-Optionen.</param>
    private static AzureApiRequest FromOptions(string parentRequestId, AzureApiRequestOptions options)
    {
        if (string.IsNullOrWhiteSpace(options.TenantId))
            throw new ArgumentException("TenantId must not be null or empty.", nameof(options.TenantId));

        if (string.IsNullOrWhiteSpace(options.Url))
            throw new ArgumentException("Url must not be null or empty.", nameof(options.Url));

        if (!string.IsNullOrWhiteSpace(options.ServicePrincipalName) &&
            options.ServicePrincipalClientId.HasValue)
        {
            throw new ArgumentException(
                "Only one of ServicePrincipalName or ServicePrincipalClientId may be specified.",
                nameof(options));
        }

        // Wenn eine interne RequestId gesetzt ist (z.B. für Retries),
        // wird diese wiederverwendet. Andernfalls wird eine neue
        // logische RequestId generiert.
        var req = new AzureApiRequest(parentRequestId, options.InternalRequestId)
        {
            TenantId                  = options.TenantId,
            Url                       = options.Url,
            Method                    = options.Method.ToUpperInvariant(),
            Body                      = options.Body,
            UseBatch                  = options.UseBatch,
            Headers                   = options.Headers ?? new Dictionary<string, string>(),
            RetryCountOverride        = options.RetryCountOverride,
            RetryDelaySecondsOverride = options.RetryDelaySecondsOverride,
            Priority                  = options.Priority,
            RetryPolicyConfig         = options.RetryPolicyConfig,
            ResultBodyType            = options.ResultBodyType,
            ServicePrincipalName      = options.ServicePrincipalName,
            ServicePrincipalClientId  = options.ServicePrincipalClientId,
            ValueFlattening           = options.ValueFlattening,
            PagingMode                = options.PagingMode,
            InternalAttempt           = options.InternalAttempt <= 0 ? 1 : options.InternalAttempt
        };

        return req;
    }
}