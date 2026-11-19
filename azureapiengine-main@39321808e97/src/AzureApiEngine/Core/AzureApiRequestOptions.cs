using System;

namespace AzureApiEngine;

/// <summary>
/// Optionen für einen Azure-API-Request, der von der Engine ausgeführt werden soll.
/// Diese Klasse beschreibt die gewünschte Konfiguration des Requests
/// (Tenant, URL, Methode, Header, Retry-Overrides, Priorität) aus Sicht des Aufrufers.
/// <para>
/// Aus diesen Optionen erzeugt die Engine intern ein <see cref="AzureApiRequest"/>-Objekt
/// über <see cref="AzureApiRequest.CreateRoot"/> bzw.
/// <see cref="AzureApiRequest.CreateChild"/>.
/// </para>
/// </summary>
public sealed class AzureApiRequestOptions
{
    /// <summary>
    /// Tenant, für den der Request ausgeführt werden soll.
    /// </summary>
    public string TenantId { get; set; } = string.Empty;

    /// <summary>
    /// Vollständige Ziel-URL (Microsoft Graph, ARM, Key Vault, Storage, ...).
    /// </summary>
    public string Url { get; set; } = string.Empty;

    /// <summary>
    /// HTTP-Methode (GET, POST, PUT, PATCH, DELETE, ...).
    /// </summary>
    public string Method { get; set; } = "GET";

    /// <summary>
    /// Optionaler Request-Body (z.B. Hashtable, PSObject).
    /// </summary>
    public object? Body { get; set; }

    /// <summary>
    /// Steuert, ob der Request für Graph-Batching berücksichtigt werden darf.
    /// </summary>
    public System.Collections.Generic.IReadOnlyDictionary<string, string> Headers { get; set; }
        = new System.Collections.Generic.Dictionary<string, string>();

    /// <summary>
    /// Steuert, ob der Request für Graph-Batching berücksichtigt werden darf.
    /// </summary>
    public bool UseBatch { get; set; } = true;

    /// <summary>
    /// Optionaler Override für die maximale Anzahl der Retry-Versuche
    /// für diesen Request (inklusive Erstversuch).
    /// Wenn null, wird der Wert aus der effektiven RetryPolicyConfig
    /// (<see cref="AzureApiRetryPolicyConfig.DefaultMaxAttempts"/> bzw.
    /// einer passenden <see cref="StatusCodeRule"/>) verwendet.
    /// </summary>
    public int? RetryCountOverride { get; set; }

    /// <summary>
    /// Optionaler, Request-spezifischer Mindestdelay (Sekunden),
    /// falls kein Retry-After-Header vorliegt. Wenn null, wird
    /// <see cref="AzureApiRetryPolicyConfig.DefaultMinDelaySeconds"/> bzw. ein
    /// regelbasierter Mindestdelay verwendet.
    /// </summary>
    public int? RetryDelaySecondsOverride { get; set; }

    /// <summary>
    /// Priorität des Requests. Kleinere Werte bedeuten höhere Priorität.
    /// Standard ist 0.
    /// </summary>
    public int Priority { get; set; } = 0;

    /// <summary>
    /// Optional: Request-spezifische Retry-Konfiguration.
    /// Wenn gesetzt, überschreibt sie die globale Engine-Config
    /// für diesen Request (z.B. andere DefaultMaxAttempts oder StatusCode-Regeln).
    /// </summary>
    public AzureApiRetryPolicyConfig? RetryPolicyConfig { get; set; }

    /// <summary>
    /// Optionaler Override für die Ausgabeform des Response-Bodys dieses Requests.
    /// Wenn null, gilt <see cref="AzureApiEngineOptions.DefaultResultBodyType"/>.
    /// </summary>
    public AzureApiResultBodyType? ResultBodyType { get; set; }

    /// <summary>
    /// Optionaler ServicePrincipalName, der für diesen Request verwendet werden soll.
    /// Wenn gesetzt, übersteuert er den globalen Default-ServicePrincipalName
    /// der Engine. Exklusiv zu <see cref="ServicePrincipalClientId"/>.
    /// </summary>
    public string? ServicePrincipalName { get; set; }

    /// <summary>
    /// Optionale ClientId (AppId) eines Service Principals, der für diesen Request
    /// verwendet werden soll. Wenn gesetzt, übersteuert er den globalen
    /// DefaultServicePrincipalClientId der Engine. Exklusiv zu
    /// <see cref="ServicePrincipalName"/>.
    /// </summary>
    public Guid? ServicePrincipalClientId { get; set; }

    /// <summary>
    /// Optionales Override für das Flattening der "value"-Property im Response-Body.
    /// Wenn gesetzt, überschreibt es die globale Engine-Option
    /// <see cref="AzureApiEngineOptions.ValueFlattening"/> für diesen Request.
    /// </summary>
    public ValueFlatteningMode? ValueFlattening { get; set; }

    /// <summary>
    /// Optionales Override für den Paging-Modus dieses Requests.
    /// Wenn gesetzt, überschreibt es die globale Engine-Option
    /// <see cref="AzureApiEngineOptions.PagingMode"/>.
    /// </summary>
    public PagingMode? PagingMode { get; set; }

    /// <summary>
    /// Interner Versuchszähler für diesen Request (1-basierend).
    /// Wird von der Engine für Retry-Logik genutzt. Caller sollten diesen Wert
    /// normalerweise nicht explizit setzen.
    /// </summary>
    internal int InternalAttempt { get; set; } = 1;

    /// <summary>
    /// Interne logische RequestId, die bei Retries wiederverwendet werden kann.
    /// Wenn null oder leer, erzeugt <see cref="AzureApiRequest"/> eine neue
    /// RequestId. Wird ausschließlich von der Engine intern gesetzt.
    /// </summary>
    internal string? InternalRequestId { get; set; }
}