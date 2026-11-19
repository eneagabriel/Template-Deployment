using System;
using System.Collections;
using System.Linq;
using System.Management.Automation;
using System.Text.Json;

namespace AzureApiEngine;

/// <summary>
/// Hilfsklasse zur Konvertierung zwischen JSON und PowerShell-kompatiblen Typen.
/// </summary>
internal static class JsonHelper
{
    /// <summary>
    /// Deserialisiert einen JSON-String in einen PS-kompatiblen Objektbaum.
    /// Entspricht grob dem Verhalten von ConvertFrom-Json in PowerShell:
    /// <list type="bullet">
    ///   <item><description>JSON-Objekt → <see cref="PSObject"/> mit NoteProperty-Membern.</description></item>
    ///   <item><description>JSON-Array → <see cref="object"/>[] mit den jeweiligen Elementen.</description></item>
    ///   <item><description>JSON-String/Number/Bool → native .NET-Typen.</description></item>
    ///   <item><description>Sonstige Typen → <c>null</c>.</description></item>
    /// </list>
    /// Falls kein gültiges JSON vorliegt, wird der ursprüngliche String zurückgegeben.
    /// </summary>
    /// <param name="json">Der zu parsende JSON-String.</param>
    /// <returns>Ein PS-kompatibler Objektbaum oder der ursprüngliche String.</returns>
    public static object? FromJson(string json)
    {
        if (string.IsNullOrWhiteSpace(json))
            return null;

        try
        {
            using var doc = JsonDocument.Parse(json);
            return ConvertElement(doc.RootElement);
        }
        catch (JsonException)
        {
            // Falls kein gültiges JSON: ursprünglichen String zurückgeben.
            return json;
        }
    }

    private static object? ConvertElement(JsonElement el) => el.ValueKind switch
    {
        JsonValueKind.Object => ConvertObject(el),
        JsonValueKind.Array  => ConvertArray(el),
        JsonValueKind.String => el.GetString(),
        JsonValueKind.Number => ConvertNumber(el),
        JsonValueKind.True   => (object)true,
        JsonValueKind.False  => false,
        _                    => null
    };

    private static PSObject ConvertObject(JsonElement el)
    {
        var pso = new PSObject();
        foreach (var prop in el.EnumerateObject())
            pso.Properties.Add(new PSNoteProperty(prop.Name, ConvertElement(prop.Value)));
        return pso;
    }

    private static object[] ConvertArray(JsonElement el)
        => el.EnumerateArray().Select(ConvertElement).ToArray()!;

    private static object ConvertNumber(JsonElement el)
    {
        if (el.TryGetInt64(out var l))  return l;
        if (el.TryGetDouble(out var d)) return d;
        return el.GetRawText();
    }
}