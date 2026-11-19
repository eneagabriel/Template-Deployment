using System;
using System.Collections.Generic;

namespace AzureApiEngine;

/// <summary>
/// Beschreibt das gewünschte Retry-Verhalten für Requests der <see cref="AzureApiEngine"/>.
/// </summary>
/// <remarks>
/// <para>
/// Diese Klasse ist rein deklarativ: sie enthält nur Konfiguration und keinerlei Logik.
/// Die Auswertung erfolgt ausschließlich in <see cref="AzureApiRetryPolicy"/>.
/// </para>
/// <para>
/// Die PolicyConfig besteht aus zwei Ebenen:
/// </para>
/// <list type="bullet">
///   <item>
///     <description>
///       <b>Defaultwerte</b> – <see cref="DefaultMaxAttempts"/> und
///       <see cref="DefaultMinDelaySeconds"/>, die gelten, wenn keine spezifische
///       Regel für einen Statuscode greift.
///     </description>
///   </item>
///   <item>
///     <description>
///       <b>Statuscode-Regeln</b> – eine Liste von <see cref="StatusCodeRule"/>.
///       Mit ihr können pro Statuscode oder Statuscode-Bereich eigene MaxAttempts und
///       MinDelaySeconds definiert werden.
///     </description>
///   </item>
/// </list>
/// </remarks>
public sealed class AzureApiRetryPolicyConfig
{
    /// <summary>
    /// Globale maximale Anzahl Versuche (inklusive Erstversuch),
    /// wenn keine spezifische Regel greift.
    /// Default: 5 (entspricht dem bisherigen Standardverhalten).
    /// </summary>
    public int DefaultMaxAttempts { get; set; } = 5;

    /// <summary>
    /// Globaler Mindestdelay (in Sekunden) zwischen zwei Versuchen,
    /// wenn keine spezifische Regel greift.
    /// Default: 0 (kein globaler Mindestdelay).
    /// </summary>
    public int DefaultMinDelaySeconds { get; set; } = 0;

    /// <summary>
    /// Regeln pro Statuscode/-Bereich. Jede Regel kann eigene MaxAttempts
    /// und MinDelaySeconds definieren.
    /// <para>
    /// Wenn eine Regel für den Statuscode vorhanden ist, hat sie Vorrang
    /// vor <see cref="DefaultMaxAttempts"/> und <see cref="DefaultMinDelaySeconds"/>.
    /// </para>
    /// <para>
    /// Wird keine Regel gefunden, greifen die Defaultwerte.
    /// </para>
    /// </summary>
    public List<StatusCodeRule> Rules { get; set; } = new();

    /// <summary>
    /// Optionaler Delay-Provider für diese Policy:
    /// (attempt, exception) → Delay.
    /// <para>
    /// Wenn gesetzt und ein nicht-null <see cref="TimeSpan"/> zurückgegeben wird,
    /// überschreibt der Provider die Standard-Backoff-Berechnung (exponentiell + Jitter)
    /// für diese Policy-Instanz.
    /// </para>
    /// <para>
    /// Wenn der Provider <c>null</c> zurückgibt oder nicht gesetzt ist,
    /// wird der Default-Backoff verwendet.
    /// </para>
    /// </summary>
    public Func<int, Exception?, TimeSpan?>? DelayProvider { get; set; }
}