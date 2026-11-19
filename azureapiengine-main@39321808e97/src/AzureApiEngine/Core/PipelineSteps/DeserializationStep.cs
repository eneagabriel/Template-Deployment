using System;
using System.Text.Json;
using System.Threading.Tasks;
using AzureApiEngine.Logging;

namespace AzureApiEngine;

/// <summary>
/// Pipeline-Schritt, der den Response-Body analysiert und optional deserialisiert.
/// Er ist verantwortlich für:
/// <list type="bullet">
///   <item><description>
///     Extraktion von NextLink-Informationen (z. B. "@odata.nextLink" oder "nextLink")
///     für Paging.
///   </description></item>
///   <item><description>
///     Extraktion einer Fehlerzusammenfassung ("code: message") aus dem JSON
///     (light oder full), die in <see cref="AzureApiResult.Error"/> abgelegt wird.
///   </description></item>
///   <item><description>
///     Deserialisierung des Bodys in einen PS-/Objektbaum, wenn der effektive
///     <see cref="AzureApiResultBodyType"/> = Object ist. Im JSON-Modus bleibt
///     der Body ein Raw-JSON-String.
///   </description></item>
/// </list>
/// <para>
/// Seit der Umstellung auf einen einheitlichen Ergebnis-Kontext verarbeitet
/// dieser Schritt genau ein Ergebnisobjekt pro Pipeline-Durchlauf:
/// <see cref="RequestContext.Result"/>.
/// </para>
/// </summary>
internal sealed class DeserializationStep : IRequestPipelineStep
{
    private readonly AzureApiEngine _engine;

    /// <summary>
    /// Erstellt einen neuen <see cref="DeserializationStep"/>.
    /// </summary>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    public DeserializationStep(AzureApiEngine engine)
    {
        _engine = engine ?? throw new ArgumentNullException(nameof(engine));
    }

    /// <summary>
    /// Führt den Deserialisierungs-/Analyse-Schritt aus:
    /// JSON parsen, Error-/NextLink-Informationen extrahieren und Body ggf. in
    /// einen Objektbaum überführen. Anschließend wird der nächste Pipeline-Schritt
    /// aufgerufen (z. B. <see cref="PagingStep"/>).
    /// </summary>
    /// <param name="context">Aktueller Request-Kontext.</param>
    /// <param name="next">Delegat für den nächsten Pipeline-Schritt.</param>
    public async Task InvokeAsync(RequestContext context, Func<Task> next)
    {
        var request       = context.Request;
        var effectiveType = request.ResultBodyType ?? _engine.Options.DefaultResultBodyType;
        var useFullError  = _engine.Options.UseFullErrorSummaryParsing;

        var result = context.Result;

        // Es gibt genau ein Ergebnis im Kontext; wenn kein Ergebnis vorhanden ist,
        // gibt es hier nichts zu tun.
        if (result is not null && result.Body is string rawJson && !string.IsNullOrWhiteSpace(rawJson))
        {
            try
            {
                using var doc = JsonDocument.Parse(rawJson);
                var root = doc.RootElement;

                // 1) Fehlerzusammenfassung extrahieren, falls Statuscode ein Fehler ist.
                string? errorSummary = null;
                if (!result.Success && result.StatusCode >= 400)
                {
                    errorSummary = useFullError
                        ? ResponseParsingHelper.TryExtractErrorSummaryFull(root)
                        : ResponseParsingHelper.TryExtractErrorSummaryLight(root);
                }

                result.Error = errorSummary;

                // 2) NextLink extrahieren (Graph: "@odata.nextLink", ARM/KeyVault: "nextLink").
                string? nextLink = TryExtractNextLinkFromRoot(root, "@odata.nextLink")
                                   ?? TryExtractNextLinkFromRoot(root, "nextLink");

                result.NextLink = string.IsNullOrWhiteSpace(nextLink) ? null : nextLink;

                // 3) Body deserialisieren, wenn Objektmodus gewünscht ist.
                if (effectiveType == AzureApiResultBodyType.Object)
                {
                    result.Body = JsonHelper.FromJson(rawJson);
                }
                else
                {
                    // Im JSON-Modus bleibt Body der Raw-JSON-String.
                    result.Body = rawJson;
                }
            }
            catch (JsonException jex)
            {
                // Wenn das JSON nicht parsebar ist, behalten wir den Raw-Body
                // und loggen nur diagnostische Informationen. Fehlerzusammenfassung
                // und NextLink bleiben dann ggf. leer.
                context.Observer?.Warn(
                    AzureApiLogEventKind.Request,
                    $"Failed to parse JSON response: {jex.Message}",
                    requestId: result.RequestId,
                    subSource: "DeserializationStep",
                    tenantId: result.TenantId);
            }
        }

        // Danach die weiteren Schritte ausführen (Paging, Flattening, ...).
        await next().ConfigureAwait(false);
    }

    /// <summary>
    /// Versucht, eine NextLink-Property mit dem angegebenen Namen aus dem
    /// JSON-Root-Element zu extrahieren.
    /// </summary>
    /// <param name="root">Root-Element des JSON-Dokuments.</param>
    /// <param name="propertyName">Name der NextLink-Property (z. B. "@odata.nextLink" oder "nextLink").</param>
    /// <returns>Der NextLink-String oder <c>null</c>, wenn keine passende Property gefunden wurde.</returns>
    private static string? TryExtractNextLinkFromRoot(JsonElement root, string propertyName)
    {
        if (root.ValueKind != JsonValueKind.Object)
            return null;

        if (root.TryGetProperty(propertyName, out var nextEl) &&
            nextEl.ValueKind == JsonValueKind.String)
        {
            var value = nextEl.GetString();
            return string.IsNullOrWhiteSpace(value) ? null : value;
        }

        return null;
    }
}