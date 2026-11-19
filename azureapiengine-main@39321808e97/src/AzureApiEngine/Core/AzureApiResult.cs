using System;
using System.Collections.Generic;

namespace AzureApiEngine;

/// <summary>
/// Ergebnis eines ausgeführten <see cref="AzureApiRequest"/>.
/// </summary>
public sealed class AzureApiResult
{
    /// <summary>
    /// ParentRequestId der zugehörigen Request-Gruppe (Root-Request).
    /// Alle Folge-Requests (Paging, Retries) teilen sich dieselbe ParentRequestId.
    /// </summary>
    public string ParentRequestId { get; init; } = string.Empty;

    /// <summary>
    /// Logische RequestId des Requests, für den dieses Ergebnis erzeugt wurde.
    /// <para>
    /// Alle physikalischen Versuche (Retries), die zu demselben logischen Request
    /// gehören, teilen sich diese Id. Die Engine garantiert, dass pro RequestId
    /// genau ein finales <see cref="AzureApiResult"/> erzeugt wird.
    /// </para>
    /// </summary>
    public string RequestId { get; init; } = string.Empty;

    /// <summary>
    /// TenantId, für den der Request ausgeführt wurde.
    /// </summary>
    public string TenantId { get; init; } = string.Empty;

    /// <summary>
    /// Request-URL, die ausgeführt wurde.
    /// </summary>
    public string Url { get; init; } = string.Empty;

    /// <summary>
    /// HTTP-Methode, die ausgeführt wurde.
    /// </summary>
    public string Method { get; init; } = string.Empty;

    /// <summary>
    /// HTTP-Statuscode der Antwort.
    /// 0 bedeutet typischerweise, dass kein HTTP-Response vorliegt
    /// (z. B. bei Cancel ohne tatsächlichen Request).
    /// </summary>
    public int StatusCode { get; init; }

    /// <summary>
    /// Gibt an, ob der Request als Erfolg betrachtet wurde
    /// (Statuscode im Bereich 2xx).
    /// </summary>
    public bool Success { get; init; }

    /// <summary>
    /// Kurzbeschreibung des Fehlers (falls <see cref="Success"/> false ist),
    /// typischerweise eine aus dem JSON extrahierte "code: message"-Kombination.
    /// Diese Eigenschaft wird im Deserialisierungs-/Analyse-Schritt aus dem JSON
    /// befüllt und ist unabhängig vom finalen Body-Typ (Json/Object/Flattened).
    /// </summary>
    public string? Error { get; set; }

    /// <summary>
    /// Response-Body in der konfigurierten Repräsentation:
    /// <list type="bullet">
    ///   <item><description>
    ///     Direkt nach der HTTP-Ausführung enthält dieser Wert den
    ///     Raw-JSON-String (falls ein JSON-Body vorhanden war).
    ///   </description></item>
    ///   <item><description>
    ///     Im Deserialisierungs-Step wird <see cref="Body"/> je nach
    ///     gewünschtem <see cref="AzureApiResultBodyType"/> ggf. in einen
    ///     PS-/Objektbaum deserialisiert (Object-Modus),
    ///     oder bleibt ein JSON-String (Json-Modus).
    ///   </description></item>
    ///   <item><description>
    ///     Im Flattening-Step kann der Body (nur im Objektmodus) auf
    ///     die "value"-Property (Array) reduziert werden.
    ///   </description></item>
    /// </list>
    /// </summary>
    public object? Body { get; set; }

    /// <summary>
    /// Dauer der Verarbeitung des Requests (inkl. aller physikalischen Versuche,
    /// die zu diesem logischen Ergebnis geführt haben).
    /// </summary>
    public TimeSpan Duration { get; init; }

    /// <summary>
    /// HTTP-Response-Header der Antwort (Status-Line ausgenommen).
    /// Schlüssel sind case-insensitive.
    /// </summary>
    public IReadOnlyDictionary<string, string> Headers { get; init; }
        = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Gibt an, ob zum Zeitpunkt der Erstellung dieses Ergebnisses noch
    /// weitere Requests für dieselbe ParentRequestId ausstehen.
    /// true = es sind noch weitere Requests offen;
    /// false = dieses Ergebnis war das letzte für diesen Parent.
    /// </summary>
    public bool HasMoreInParent { get; set; }

    /// <summary>
    /// Zeitstempel (UTC) zum Zeitpunkt der Ergebnis-Erstellung.
    /// </summary>
    public DateTimeOffset Timestamp { get; init; } = DateTimeOffset.UtcNow;

    /// <summary>
    /// Gibt an, ob dieser Request durch einen Stop/Cancel (Benutzer-/Engine-
    /// Entscheidung) abgebrochen wurde. Policy-gesteuerte Abbrüche (MaxAttempts,
    /// nicht retry-bare Statuscodes, Fehlerantworten) setzen dieses Flag nicht.
    /// </summary>
    public bool Cancelled { get; init; }

    /// <summary>
    /// Intern verwendete NextLink-Information, die im Deserialisierungs-/Analyse-Step
    /// aus dem JSON extrahiert wird. Der Paging-Step nutzt ausschließlich dieses
    /// Feld, um Folge-Requests zu enqueuen. Für Consumer der Engine ist diese
    /// Eigenschaft nicht vorgesehen; sie dient ausschließlich der internen Steuerung.
    /// </summary>
    internal string? NextLink { get; set; }
}

/// <summary>
/// Tokeneintrag (Access Token + Ablaufzeitpunkt + TenantId + optionaler Benutzer-UPN).
/// Wird vom <see cref="IMultiTenantMsalProvider"/> und dem <see cref="TokenIsolationStore"/> verwendet.
/// </summary>
/// <param name="Token">Access Token.</param>
/// <param name="ExpiresAt">Ablaufzeitpunkt (UTC) des Tokens.</param>
/// <param name="TenantId">
/// TenantId (GUID) des Tenants, für den das Token ausgestellt wurde.
/// Kann bei Bedarf zur eindeutigen Zuordnung im Token-Store verwendet werden.
/// </param>
/// <param name="UserPrincipalName">
/// Optionaler Benutzer-UPN (z. B. "user@contoso.com") bei interaktiven Logins.
/// Kann genutzt werden, um zusätzliche Domänen-Mappings abzuleiten.
/// </param>
public sealed record TokenEntry(
    string         Token,
    DateTimeOffset ExpiresAt,
    string?        TenantId           = null,
    string?        UserPrincipalName  = null);