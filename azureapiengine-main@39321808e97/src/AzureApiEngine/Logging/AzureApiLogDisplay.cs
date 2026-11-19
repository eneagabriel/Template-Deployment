using System;
using System.Linq;

namespace AzureApiEngine.Logging;

/// <summary>
/// Zentrale Hilfsklasse für die Darstellung von Log-Leveln und Event-Kategorien
/// sowie für die Berechnung sinnvoller Spaltenbreiten in Text-Logs.
/// <para>
/// Ziel:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Einheitliche Textrepräsentation von <see cref="AzureApiLogLevel"/> und
///     <see cref="AzureApiLogEventKind"/> (z.B. "Information" → "Info").
///   </description></item>
///   <item><description>
///     Vermeidung doppelter <c>switch</c>-Logik in einzelnen Observer-Implementierungen.
///   </description></item>
///   <item><description>
///     Dynamische Berechnung der Spaltenbreite für Level- und Kind-Spalten auf Basis
///     der tatsächlich angezeigten Texte.
///   </description></item>
/// </list>
/// </summary>
internal static class AzureApiLogDisplay
{
    /// <summary>
    /// Liefert den anzuzeigenden Text für einen <see cref="AzureApiLogLevel"/>.
    /// <para>
    /// Wichtig: die Ausgabe kann von der Enum-Bezeichnung abweichen, z. B.
    /// <see cref="AzureApiLogLevel.Information"/> → "Info".
    /// Änderungen an der Darstellung müssen nur hier vorgenommen werden.
    /// </para>
    /// </summary>
    /// <param name="level">Loglevel.</param>
    /// <returns>Darstellungs-Text (z.B. "Info", "Warning").</returns>
    public static string GetLevelText(AzureApiLogLevel level) => level switch
    {
        AzureApiLogLevel.Trace       => "Trace",
        AzureApiLogLevel.Debug       => "Debug",
        AzureApiLogLevel.Information => "Info",
        AzureApiLogLevel.Warning     => "Warning",
        AzureApiLogLevel.Error       => "Error",
        AzureApiLogLevel.Critical    => "Critical",
        AzureApiLogLevel.None        => "None",
        _                            => level.ToString()
    };

    /// <summary>
    /// Liefert den anzuzeigenden Text für einen <see cref="AzureApiLogEventKind"/>.
    /// Standardmäßig wird der Enum-Name verwendet.
    /// </summary>
    /// <param name="kind">Event-Kategorie.</param>
    /// <returns>Darstellungs-Text für die Kategorie.</returns>
    public static string GetKindText(AzureApiLogEventKind kind)
        => kind.ToString();

    /// <summary>
    /// Liefert die Konsole-Farbe für einen Loglevel.
    /// Wird vom <see cref="ConsoleAzureApiObserver"/> verwendet, um farbige Ausgabe
    /// konsistent und zentral zu steuern.
    /// </summary>
    /// <param name="level">Loglevel.</param>
    /// <returns>Zu verwendende <see cref="ConsoleColor"/>.</returns>
    public static ConsoleColor GetConsoleColor(AzureApiLogLevel level) => level switch
    {
        AzureApiLogLevel.Trace       => ConsoleColor.DarkGray,
        AzureApiLogLevel.Debug       => ConsoleColor.Gray,
        AzureApiLogLevel.Information => ConsoleColor.Green,
        AzureApiLogLevel.Warning     => ConsoleColor.Yellow,
        AzureApiLogLevel.Error       => ConsoleColor.DarkRed,
        AzureApiLogLevel.Critical    => ConsoleColor.Red,
        _                            => ConsoleColor.White
    };

    /// <summary>
    /// Maximale Spaltenbreite für die Level-Spalte basierend auf der tatsächlich
    /// anzuzeigenden Textrepräsentation (siehe <see cref="GetLevelText"/>).
    /// </summary>
    public static int LevelWidth { get; } =
        Enum.GetValues<AzureApiLogLevel>()
            .Select(GetLevelText)
            .Max(s => s.Length);

    /// <summary>
    /// Maximale Spaltenbreite für die Kind-Spalte basierend auf der
    /// Textrepräsentation von <see cref="AzureApiLogEventKind"/>.
    /// </summary>
    public static int KindWidth { get; } =
        Enum.GetValues<AzureApiLogEventKind>()
            .Select(GetKindText)
            .Max(s => s.Length);
}