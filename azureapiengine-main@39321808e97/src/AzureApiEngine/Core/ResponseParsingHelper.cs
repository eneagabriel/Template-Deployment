using System;
using System.Text;
using System.Text.Json;

namespace AzureApiEngine;

/// <summary>
/// Hilfsfunktionen zur Auswertung von HTTP-Response-Bodies für Fehlerzusammenfassungen.
/// </summary>
/// <remarks>
/// <para>
/// Es werden zwei Detailstufen für die Fehlermeldung unterstützt:
/// </para>
/// <list type="bullet">
///   <item><description>
///     <b>Light</b> – kurze, bereinigte Zusammenfassung (max. 120 Zeichen, ohne
///     Steuerzeichen und mehrfachen Leerzeichen), ideal für kompakte Logs.
///   </description></item>
///   <item><description>
///     <b>Full</b> – möglichst vollständige Kombination aus Error-Code und Message,
///     z. B. <c>"InvalidInput: The property 'foo' is invalid..."</c>.
///   </description></item>
/// </list>
/// <para>
/// Beide Varianten nutzen dieselbe JSON-Analyse: es wird eine Struktur im Stil von
/// </para>
/// <code>
/// {
///   "error": {
///     "code": "InvalidInput",
///     "message": "..."          // oder { "lang": "en", "value": "..." }
///   }
/// }
/// </code>
/// <para>
/// erwartet. Die Storage-Table-typische Form <c>message { lang, value }</c> wird
/// ebenfalls unterstützt.
/// </para>
/// </remarks>
internal static class ResponseParsingHelper
{
    /// <summary>
    /// Liefert eine leichte, komprimierte Fehlerzusammenfassung für einen
    /// HTTP-Response-Body, basierend auf einem bereits geparsten JSON-Root-Element.
    /// </summary>
    /// <param name="root">
    /// Root-Element des JSON-Dokuments, typischerweise aus
    /// <see cref="JsonDocument.RootElement"/> eines HTTP-Response-Bodys.
    /// </param>
    /// <returns>
    /// Eine kurze Fehlerzusammenfassung (max. 120 Zeichen) oder <c>null</c>,
    /// wenn keine passenden Felder gefunden wurden.
    /// </returns>
    internal static string? TryExtractErrorSummaryLight(JsonElement root)
    {
        var (code, message) = ExtractErrorParts(root);
        if (code is null && message is null)
            return null;

        return BuildLightErrorMessage(code, message);
    }

    /// <summary>
    /// Liefert eine vollständige Fehlerzusammenfassung für einen HTTP-Response-Body,
    /// basierend auf einem bereits geparsten JSON-Root-Element.
    /// </summary>
    /// <param name="root">
    /// Root-Element des JSON-Dokuments, typischerweise aus
    /// <see cref="JsonDocument.RootElement"/> eines HTTP-Response-Bodys.
    /// </param>
    /// <returns>
    /// Eine ausführliche Fehlerbeschreibung (z. B. <c>"InvalidInput: ..."</c>)
    /// oder <c>null</c>, wenn keine passenden Felder gefunden wurden.
    /// </returns>
    internal static string? TryExtractErrorSummaryFull(JsonElement root)
    {
        var (code, message) = ExtractErrorParts(root);
        if (code is null && message is null)
            return null;

        return BuildFullErrorMessage(code, message);
    }

    /// <summary>
    /// Kernlogik zur Extraktion der Felder <c>code</c> und <c>message</c> aus einem
    /// JSON-Root-Element.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Erwartet eine Struktur der Form:
    /// </para>
    /// <code>
    /// {
    ///   "error": {
    ///     "code": "SomeCode",
    ///     "message": "Some message"
    ///   }
    /// }
    /// </code>
    /// <para>
    /// oder – wie z. B. bei Azure Storage –:
    /// </para>
    /// <code>
    /// {
    ///   "error": {
    ///     "code": "InvalidInput",
    ///     "message": {
    ///       "lang":  "en-US",
    ///       "value": "The property 'foo' is invalid."
    ///     }
    ///   }
    /// }
    /// </code>
    /// </remarks>
    /// <param name="root">Root-Element des JSON-Dokuments.</param>
    /// <returns>
    /// Ein Tupel aus (Code, Message), wobei einer oder beide Einträge <c>null</c>
    /// sein können, wenn keine entsprechenden Felder gefunden wurden.
    /// </returns>
    private static (string? Code, string? Message) ExtractErrorParts(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object)
            return (null, null);

        if (!root.TryGetProperty("error", out var errorEl) ||
            errorEl.ValueKind != JsonValueKind.Object)
            return (null, null);

        string? code    = null;
        string? message = null;

        // "code" direkt unter "error"
        if (errorEl.TryGetProperty("code", out var codeEl) &&
            codeEl.ValueKind == JsonValueKind.String)
        {
            code = codeEl.GetString();
        }

        // "message" kann String oder Objekt mit "value" sein
        if (errorEl.TryGetProperty("message", out var msgEl))
        {
            if (msgEl.ValueKind == JsonValueKind.String)
            {
                message = msgEl.GetString();
            }
            else if (msgEl.ValueKind == JsonValueKind.Object &&
                     msgEl.TryGetProperty("value", out var valEl) &&
                     valEl.ValueKind == JsonValueKind.String)
            {
                // Storage-typische Struktur: message { lang, value }
                message = valEl.GetString();
            }
        }

        if (string.IsNullOrWhiteSpace(code) && string.IsNullOrWhiteSpace(message))
            return (null, null);

        return (code, message);
    }

    /// <summary>
    /// Baut eine kurze (Light-)Fehlermeldung aus Code und Message.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Verhalten:
    /// </para>
    /// <list type="bullet">
    ///   <item><description>
    ///     Code und Message werden zu einem Rohstring kombiniert
    ///     (z. B. <c>"InvalidInput: The property 'foo' is invalid."</c>).
    ///   </description></item>
    ///   <item><description>
    ///     Alle Steuerzeichen und alle Arten von Whitespace (inkl. Zeilenumbrüche,
    ///     Tabs) werden zu einfachen Leerzeichen normalisiert.
    ///   </description></item>
    ///   <item><description>
    ///     Mehrfache Leerzeichen werden zu einem Leerzeichen zusammengefasst.
    ///   </description></item>
    ///   <item><description>
    ///     Der resultierende Text wird auf maximal 120 Zeichen gekürzt
    ///     und mit "…" versehen, falls er länger ist.
    ///   </description></item>
    /// </list>
    /// </remarks>
    /// <param name="code">Extrahierter Error-Code oder <c>null</c>.</param>
    /// <param name="message">Extrahierte Error-Message oder <c>null</c>.</param>
    /// <returns>
    /// Ein komprimierter Fehlersummary-String, nie <c>null</c>, aber ggf. leer.
    /// </returns>
    private static string BuildLightErrorMessage(string? code, string? message)
    {
        // Basis: Code + Message zu einem Rohstring zusammenführen
        string raw;
        if (!string.IsNullOrEmpty(code) && !string.IsNullOrEmpty(message))
            raw = $"{code}: {message}";
        else
            raw = code ?? message ?? string.Empty;

        if (string.IsNullOrWhiteSpace(raw))
            return string.Empty;

        // Steuerzeichen entfernen, Whitespace normalisieren
        var normalized = NormalizeWhitespace(raw);

        // Auf 120 Zeichen begrenzen
        if (normalized.Length > 120)
            normalized = normalized[..120] + "…";

        return normalized;
    }

    /// <summary>
    /// Baut eine vollständige Fehlermeldung aus Code und Message.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Wenn sowohl Code als auch Message vorhanden sind, wird
    /// <c>"Code: Message"</c> zurückgegeben. Andernfalls wird der jeweils
    /// vorhandene Wert zurückgegeben.
    /// </para>
    /// </remarks>
    /// <param name="code">Extrahierter Error-Code oder <c>null</c>.</param>
    /// <param name="message">Extrahierte Error-Message oder <c>null</c>.</param>
    /// <returns>
    /// Eine ausführliche Fehlermeldung oder ein leerer String,
    /// wenn weder Code noch Message gesetzt sind.
    /// </returns>
    private static string BuildFullErrorMessage(string? code, string? message)
    {
        if (!string.IsNullOrEmpty(code) && !string.IsNullOrEmpty(message))
            return $"{code}: {message}";
        return code ?? message ?? string.Empty;
    }

    /// <summary>
    /// Normalisiert einen Text, indem alle Steuerzeichen entfernt und
    /// alle Whitespace-Sequenzen (inkl. Zeilenumbrüche und Tabs) zu einem
    /// einzelnen Leerzeichen zusammengefasst werden.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Beispiel:
    /// </para>
    /// <code>
    /// "Line1\r\n   Line2\tLine3"
    /// </code>
    /// <para>
    /// wird zu:
    /// </para>
    /// <code>
    /// "Line1 Line2 Line3"
    /// </code>
    /// </remarks>
    /// <param name="input">Der zu normalisierende Text.</param>
    /// <returns>Der normalisierte Text ohne führende/trailende Leerzeichen.</returns>
    private static string NormalizeWhitespace(string input)
    {
        var sb   = new StringBuilder(input.Length);
        var inWs = false;

        foreach (var ch in input)
        {
            if (char.IsControl(ch) || char.IsWhiteSpace(ch))
            {
                if (!inWs)
                {
                    sb.Append(' ');
                    inWs = true;
                }
            }
            else
            {
                sb.Append(ch);
                inWs = false;
            }
        }

        // Anfang/Ende bereinigen, falls wir mit Leerzeichen beginnen/enden.
        return sb.ToString().Trim();
    }
}