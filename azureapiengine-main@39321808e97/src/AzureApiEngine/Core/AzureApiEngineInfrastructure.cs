using System.Net;
using System.Net.Http;

namespace AzureApiEngine;

/// <summary>
/// Kapselt die Infrastruktur-Komponenten, die von <see cref="AzureApiEngine"/>
/// verwendet werden: HTTP-Handler/Client, Routing, HTTP-Executor,
/// Request-Queue und BatchBuilder.
/// </summary>
internal sealed class AzureApiEngineInfrastructure
{
    /// <summary>HTTP-Handler für den internen <see cref="HttpClient"/>.</summary>
    public HttpMessageHandler HttpHandler { get; }

    /// <summary>HTTP-Client, der von <see cref="IAzureApiHttpExecutor"/> verwendet wird.</summary>
    public HttpClient HttpClient { get; }

    /// <summary>Routing-Policy für URLs (Graph/ARM/KeyVault/Storage).</summary>
    public IAzureApiRoutingPolicy RoutingPolicy { get; }

    /// <summary>
    /// HTTP-Executor, der Requests tatsächlich sendet und Tokens bezieht.
    /// </summary>
    public IAzureApiHttpExecutor HttpExecutor { get; }

    /// <summary>
    /// Request-Quelle (z.B. Priority-Queue), aus der Worker Requests lesen.
    /// </summary>
    public IAzureApiRequestSource RequestSource { get; }

    /// <summary>
    /// BatchBuilder, der geeignete Requests in Graph-Batches gruppiert.
    /// </summary>
    public IAzureApiBatchBuilder BatchBuilder { get; }

    /// <summary>
    /// Erstellt eine neue Infrastruktur mit den angegebenen oder Default-Komponenten.
    /// </summary>
    /// <param name="options">Engine-Optionen, z.B. Timeout, Queuegrößen, Batching-Parameter.</param>
    /// <param name="engine">Zugehörige <see cref="AzureApiEngine"/>-Instanz.</param>
    /// <param name="handler">
    /// Optionaler <see cref="HttpMessageHandler"/> für den internen <see cref="HttpClient"/>.
    /// Wenn <c>null</c>, wird ein <see cref="SocketsHttpHandler"/> mit Standard-Konfiguration verwendet.
    /// </param>
    /// <param name="routing">
    /// Optionale Routing-Policy. Wenn <c>null</c>, wird <see cref="DefaultAzureApiRoutingPolicy"/> verwendet.
    /// </param>
    /// <param name="httpExecutor">
    /// Optionaler HTTP-Executor. Wenn <c>null</c>, wird <see cref="DefaultAzureApiHttpExecutor"/> verwendet.
    /// </param>
    /// <param name="requestSource">
    /// Optionale Request-Quelle. Wenn <c>null</c>, wird <see cref="PriorityRequestQueue"/> verwendet.
    /// </param>
    /// <param name="batchBuilder">
    /// Optionaler BatchBuilder. Wenn <c>null</c>, wird ein
    /// <see cref="DefaultAzureApiBatchBuilder"/> mit dem in
    /// <see cref="AzureApiEngineOptions.GraphMicroBatchWindowMs"/> konfigurierten
    /// Micro-Batching-Fenster verwendet.
    /// </param>
    public AzureApiEngineInfrastructure(
        AzureApiEngineOptions    options,
        AzureApiEngine           engine,
        HttpMessageHandler?      handler       = null,
        IAzureApiRoutingPolicy?  routing       = null,
        IAzureApiHttpExecutor?   httpExecutor  = null,
        IAzureApiRequestSource?  requestSource = null,
        IAzureApiBatchBuilder?   batchBuilder  = null)
    {
        RoutingPolicy = routing ?? new DefaultAzureApiRoutingPolicy();

        var socketsHandler = handler as SocketsHttpHandler ?? new SocketsHttpHandler
        {
            UseProxy               = true,
            Proxy                  = HttpClient.DefaultProxy,
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate
        };

        HttpHandler = socketsHandler;
        HttpClient  = new HttpClient(HttpHandler)
        {
            Timeout = options.RequestTimeout
        };

        RequestSource = requestSource ?? new PriorityRequestQueue(options.MaxQueueSize);

        // BatchBuilder: entweder explizit übergeben oder Default mit Micro-Batch-Window
        // aus den Engine-Optionen (GraphMicroBatchWindowMs).
        BatchBuilder = batchBuilder ?? new DefaultAzureApiBatchBuilder(options.GraphMicroBatchWindowMs);

        HttpExecutor = httpExecutor ?? new DefaultAzureApiHttpExecutor(HttpClient, engine, engine.TokenStore);
    }
}