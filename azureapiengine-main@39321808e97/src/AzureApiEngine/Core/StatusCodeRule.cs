using System;

namespace AzureApiEngine;

/// <summary>
/// Beschreibt eine Retry-Regel für einen HTTP-Statuscode oder einen Bereich.
/// </summary>
/// <remarks>
/// Eine Regel gilt für alle HTTP-Statuscodes im Bereich
/// <see cref="FromStatusCode"/> bis <see cref="ToStatusCode"/> (inklusive).
/// Sie definiert:
/// <list type="bullet">
///   <item><description>
///     <see cref="MaxAttempts"/> – maximale Anzahl der Versuche (inkl. Erstversuch),
///     für diesen Statuscode-Bereich.
///   </description></item>
///   <item><description>
///     <see cref="MinDelaySeconds"/> – Mindestdelay (Sekunden) zwischen Retries
///     für diesen Statuscode-Bereich.
///   </description></item>
/// </list>
/// Die Auswertung erfolgt in <see cref="AzureApiRetryPolicy"/>.
/// </remarks>
public sealed class StatusCodeRule
{
    /// <summary>
    /// Untere Grenze des Statuscode-Bereichs (inklusive).
    /// </summary>
    public int FromStatusCode { get; set; }

    /// <summary>
    /// Obere Grenze des Statuscode-Bereichs (inklusive).
    /// Wenn identisch zu <see cref="FromStatusCode"/>, beschreibt die Regel
    /// genau einen Statuscode.
    /// </summary>
    public int ToStatusCode { get; set; }

    /// <summary>
    /// Maximale Anzahl der Versuche (inklusive Erstversuch) für diesen
    /// Statuscode-Bereich. Muss &gt;= 1 sein.
    /// </summary>
    public int MaxAttempts { get; set; } = 1;

    /// <summary>
    /// Mindestdelay (in Sekunden) zwischen zwei Versuchen für diesen
    /// Statuscode-Bereich. Wenn 0, gibt es keinen statuscodespezifischen
    /// Mindestdelay; es gelten ggf. globale Defaults oder per Request Overrides.
    /// </summary>
    public int MinDelaySeconds { get; set; } = 0;

    /// <summary>
    /// Validiert die Regel und wirft bei ungültigen Werten eine
    /// <see cref="ArgumentOutOfRangeException"/>.
    /// </summary>
    public void Validate()
    {
        if (FromStatusCode < 100 || FromStatusCode > 599)
            throw new ArgumentOutOfRangeException(nameof(FromStatusCode), "FromStatusCode must be between 100 and 599.");
        if (ToStatusCode < 100 || ToStatusCode > 599)
            throw new ArgumentOutOfRangeException(nameof(ToStatusCode), "ToStatusCode must be between 100 and 599.");
        if (ToStatusCode < FromStatusCode)
            throw new ArgumentOutOfRangeException(nameof(ToStatusCode), "ToStatusCode must be >= FromStatusCode.");
        if (MaxAttempts < 1)
            throw new ArgumentOutOfRangeException(nameof(MaxAttempts), "MaxAttempts must be >= 1.");
        if (MinDelaySeconds < 0)
            throw new ArgumentOutOfRangeException(nameof(MinDelaySeconds), "MinDelaySeconds must be >= 0.");
    }

    /// <summary>
    /// Prüft, ob der gegebene Statuscode in den Bereich dieser Regel fällt.
    /// </summary>
    /// <param name="statusCode">HTTP-Statuscode.</param>
    /// <returns><c>true</c>, wenn der Code im Bereich liegt, andernfalls <c>false</c>.</returns>
    public bool Matches(int statusCode)
        => statusCode >= FromStatusCode && statusCode <= ToStatusCode;
}