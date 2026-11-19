using System;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Management.Automation;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Standard-HTTP-Executor für die AzureApiEngine.
/// Nutzt einen gemeinsamen <see cref="HttpClient"/> und den <see cref="TokenIsolationStore"/>
/// zur Token-Bereitstellung (Service-Principals + Benutzer-Tokens).
/// </summary>
public sealed class DefaultAzureApiHttpExecutor : IAzureApiHttpExecutor
{
    private readonly HttpClient          _http;
    private readonly AzureApiEngine      _engine;
    private readonly TokenIsolationStore _tokenStore;

    /// <summary>
    /// Erstellt einen neuen <see cref="DefaultAzureApiHttpExecutor"/>.
    /// </summary>
    /// <param name="http">Gemeinsamer <see cref="HttpClient"/> für alle Requests.</param>
    /// <param name="engine">Die zugehörige Engine (für Optionen/Provider/Observer).</param>
    /// <param name="tokenStore">Token-Store für Tenant+Scope-basierte Tokens.</param>
    public DefaultAzureApiHttpExecutor(
        HttpClient          http,
        AzureApiEngine      engine,
        TokenIsolationStore tokenStore)
    {
        _http       = http       ?? throw new ArgumentNullException(nameof(http));
        _engine     = engine     ?? throw new ArgumentNullException(nameof(engine));
        _tokenStore = tokenStore ?? throw new ArgumentNullException(nameof(tokenStore));
    }

    /// <summary>
    /// Sendet einen HTTP-Request für eine AzureApiRequest mit gegebenem ApiType,
    /// Scope und ScopeKind (Graph/Arm/KeyVault/Storage/Default).
    /// </summary>
    /// <param name="request">Zu sendender Request.</param>
    /// <param name="apiType">API-Typ (z. B. "Graph", "Arm"). Wird für Logs/CircuitBreaker genutzt.</param>
    /// <param name="scope">Ressourcen-Scope, z.B. https://graph.microsoft.com/.default.</param>
    /// <param name="scopeKind">
    /// Logischer Scope-Typ, der im <see cref="IMultiTenantMsalProvider"/> zur Auswahl
    /// der passenden App-Registrierung verwendet wird.
    /// </param>
    /// <param name="ct">
    /// CancellationToken für den Vorgang. Dieses Token wird intern immer mit dem
    /// Engine-weiten Token verknüpft, sodass Engine-Stop/Dispose alle laufenden
    /// HTTP-Aufrufe und Tokenakquisen zuverlässig abbricht.
    /// </param>
    public async Task<HttpResponseMessage> SendAsync(
        AzureApiRequest  request,
        string           apiType,
        string           scope,
        ApiResourceScope scopeKind,
        CancellationToken ct)
    {
        if (request is null)                    throw new ArgumentNullException(nameof(request));
        if (string.IsNullOrWhiteSpace(apiType)) throw new ArgumentException("apiType must not be null or empty.", nameof(apiType));
        if (string.IsNullOrWhiteSpace(scope))   throw new ArgumentException("scope must not be null or empty.", nameof(scope));

        // Engine-weiten Token mit Aufrufer-Token verknüpfen.
        // So reagiert der Executor sowohl auf EngineStop als auch auf
        // externe Abbrüche (z.B. Cmdlet-Stop).
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_engine.EngineToken, ct);
        var effectiveToken  = linkedCts.Token;

        // 1) Token über IdentityCoordinator ermitteln.
        var token = await _engine.IdentityCoordinator.GetTokenAsync(
                request.TenantId,
                scope,
                scopeKind,
                request.ServicePrincipalName,
                request.ServicePrincipalClientId,
                effectiveToken)
            .ConfigureAwait(false);

        _engine.Observer?.Trace(
            AzureApiLogEventKind.Generic,
            $"Resolved access token from coordinator (ApiType={apiType}, Scope={scope}, ScopeKind={scopeKind}, Url={request.Url}).",
            requestId: request.RequestId,
            subSource: "HttpExecutor",
            tenantId: request.TenantId);

        // 2) HTTP-RequestMessage aufbauen.
        var msg = new HttpRequestMessage(new HttpMethod(request.Method), request.Url);
        msg.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);

        // Zusätzliche Header übernehmen.
        foreach (var kv in request.Headers)
            msg.Headers.TryAddWithoutValidation(kv.Key, kv.Value);

        // 3) Body serialisieren (falls vorhanden).
        if (request.Body is not null)
        {
            string json;

            // a) Fertiger JSON-String direkt verwenden (z.B. aus Get-Content oder Literal)
            if (request.Body is string rawJsonString)
            {
                json = rawJsonString;
            }
            // b) PSObject, das einen String umschließt → ebenfalls 1:1 JSON-String
            else if (request.Body is PSObject pso && pso.BaseObject is string rawJsonFromPs)
            {
                json = rawJsonFromPs;
            }
            else
            {
                // c) Alle anderen Typen (Hashtable, PSCustomObject, Arrays, etc.)
                //    → in eine für System.Text.Json geeignete Struktur normalisieren
                try
                {
                    var options = new JsonSerializerOptions
                    {
                        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
                    };

                    var normalized = NormalizeBody(request.Body);
                    json = JsonSerializer.Serialize(normalized, options);
                }
                catch (JsonException jex)
                {
                    // Fehler bei der Serialisierung (z.B. zyklische Referenzen, zu tiefer Objektbaum)
                    throw new InvalidOperationException(
                        $"Failed to serialize request body of type [{request.Body.GetType().FullName}]. " +
                        "The object graph may contain cycles or exceed the maximum depth. " +
                        "Ensure the body is a plain Hashtable/PSCustomObject/Dictionary without complex PowerShell members.",
                        jex);
                }
            }

            _engine.Observer?.Trace(
                AzureApiLogEventKind.Diagnostic,
                $"Outgoing JSON body: {json}",
                requestId: request.RequestId,
                subSource: "HttpExecutor",
                tenantId: request.TenantId);

            msg.Content = new StringContent(json, Encoding.UTF8);
            msg.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        }

        // 4) Request senden (mit Engine-gebundenem Token).
        return await _http.SendAsync(msg, HttpCompletionOption.ResponseContentRead, effectiveToken)
                          .ConfigureAwait(false);
    }

    /// <summary>
    /// Sendet einen Graph-Batch-Request gegen https://graph.microsoft.com/{version}/$batch.
    /// </summary>
    /// <param name="tenantId">TenantId, für den der Batch ausgeführt wird.</param>
    /// <param name="scope">Scope/Resource, z.B. https://graph.microsoft.com/.default.</param>
    /// <param name="scopeKind">
    /// Logischer Scope-Typ, z.B. <see cref="ApiResourceScope.Graph"/>, für die Auswahl der App-Registrierung.
    /// </param>
    /// <param name="version">Graph-Version ("v1.0" oder "beta").</param>
    /// <param name="batchJson">Batch-Request-Body als JSON-String.</param>
    /// <param name="ct">
    /// CancellationToken für den Vorgang. Dieses Token wird intern immer mit dem
    /// Engine-weiten Token verknüpft, sodass Engine-Stop/Dispose alle laufenden
    /// Batch-Aufrufe und Tokenakquisen zuverlässig abbricht.
    /// </param>
    public async Task<HttpResponseMessage> SendBatchAsync(
        string            tenantId,
        string            scope,
        ApiResourceScope  scopeKind,
        string            version,
        string            batchJson,
        CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(tenantId)) throw new ArgumentException("tenantId must not be null or empty.", nameof(tenantId));
        if (string.IsNullOrWhiteSpace(scope))    throw new ArgumentException("scope must not be null or empty.", nameof(scope));
        if (string.IsNullOrWhiteSpace(version))  throw new ArgumentException("version must not be null or empty.", nameof(version));
        if (batchJson is null)                  throw new ArgumentNullException(nameof(batchJson));

        // EngineToken mit Aufrufer-Token verknüpfen.
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_engine.EngineToken, ct);
        var effectiveToken  = linkedCts.Token;

        var token = await _engine.IdentityCoordinator.GetTokenAsync(
                tenantId,
                scope,
                scopeKind,
                perRequestSpName: null,
                perRequestSpClientId: null,
                effectiveToken)
            .ConfigureAwait(false);

        _engine.Observer?.Trace(
            AzureApiLogEventKind.Generic,
            $"Resolved access token for batch request (Scope={scope}, ScopeKind={scopeKind}, Version={version}).",
            subSource: "HttpExecutor",
            tenantId: tenantId);

        var batchUrl = $"https://graph.microsoft.com/{version}/$batch";

        var msg = new HttpRequestMessage(HttpMethod.Post, batchUrl);
        msg.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        msg.Content = new StringContent(batchJson, Encoding.UTF8, "application/json");

        return await _http.SendAsync(msg, HttpCompletionOption.ResponseContentRead, effectiveToken)
                          .ConfigureAwait(false);
    }

    /// <summary>
    /// Normalisiert den Request-Body, sodass er für System.Text.Json gut serialisierbar ist:
    /// <list type="bullet">
    ///   <item><description>PSCustomObject / PSObject → Dictionary&lt;string, object?&gt;.</description></item>
    ///   <item><description>Dictionaries/Hashtables → Dictionary&lt;string, object?&gt;.</description></item>
    ///   <item><description>IEnumerable → Array von normalisierten Elementen.</description></item>
    ///   <item><description>Primitive/ValueTypes/Strings → unverändert.</description></item>
    /// </list>
    /// Wichtiger Spezialfall:
    /// <para>
    /// Ein aus PowerShell übergebener JSON-String kommt häufig als PSObject-Wrapper,
    /// dessen <see cref="PSObject.BaseObject"/> ein <see cref="string"/> ist. Dieser
    /// muss als String behandelt werden, damit nicht jedes Zeichen einzeln serialisiert
    /// wird (was u.a. zu einem Array und in PowerShell nur einer "Length"-Property führt).
    /// </para>
    /// </summary>
    private static object? NormalizeBody(object? body)
    {
        // Null bleibt null
        if (body is null)
            return null;

        // Reine Strings oder ValueTypes unverändert zurückgeben
        if (body is string || body is ValueType)
            return body;

        // PSObject speziell behandeln
        if (body is PSObject pso)
        {
            // Spezialfall: PSObject, das nur einen String umschließt (z.B. JSON-String).
            if (pso.BaseObject is string s)
                return s;

            // Allgemeiner Fall: PSCustomObject mit Properties
            var result = new System.Collections.Generic.Dictionary<string, object?>(StringComparer.OrdinalIgnoreCase);

            foreach (var prop in pso.Properties)
            {
                if (!prop.IsGettable || string.IsNullOrEmpty(prop.Name))
                    continue;

                var value = prop.Value;

                if (value is PSObject nested)
                    result[prop.Name] = NormalizeBody(nested);
                else
                    result[prop.Name] = NormalizeBody(value);
            }

            return result;
        }

        // IDictionary (Hashtable, Dictionary, ...) in Dictionary<string, object?> umwandeln
        if (body is System.Collections.IDictionary dict)
        {
            var result = new System.Collections.Generic.Dictionary<string, object?>(StringComparer.OrdinalIgnoreCase);
            foreach (System.Collections.DictionaryEntry entry in dict)
            {
                if (entry.Key is null) continue;
                var key = entry.Key.ToString() ?? string.Empty;
                result[key] = NormalizeBody(entry.Value);
            }
            return result;
        }

        // IEnumerable (aber kein PSObject; das haben wir oben schon abgefangen)
        if (body is System.Collections.IEnumerable enumerable)
        {
            var list = new System.Collections.Generic.List<object?>();
            foreach (var item in enumerable)
            {
                list.Add(NormalizeBody(item));
            }
            return list.ToArray();
        }

        // Fallback: beliebiges Objekt in PSObject wrappen und erneut normalisieren
        var wrapped = PSObject.AsPSObject(body);
        return NormalizeBody(wrapped);
    }
}