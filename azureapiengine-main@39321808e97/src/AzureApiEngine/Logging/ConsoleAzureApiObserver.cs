using System;

namespace AzureApiEngine.Logging;

/// <summary>
/// Observer-Implementierung, die Logs direkt in die Konsole schreibt.
/// Verwendet farbige Ausgabe im Format:
/// <para>
/// Ohne TenantId/RequestId:
/// </para>
/// <code>
/// yyyy-MM-ddTHH:mm:ss.fffzzz | Level      | Kind             | -                                   | -                                   | Nachricht
/// </code>
/// <para>
/// mit TenantId/RequestId:
/// </para>
/// <code>
/// yyyy-MM-ddTHH:mm:ss.fffzzz | Level      | Kind             | TenantId         | RequestId        | Nachricht
/// </code>
/// </summary>
public sealed class ConsoleAzureApiObserver : IAzureApiObserver
{
    /// <summary>
    /// Globales Lock-Objekt, um Logzeilen thread-sicher und atomar
    /// in die Konsole zu schreiben (ähnlich wie log4net mit ConsoleAppender).
    /// </summary>
    private static readonly object _sync = new();
    
    /// <summary>
    /// Erstellt einen neuen <see cref="ConsoleAzureApiObserver"/>.
    /// </summary>
    public ConsoleAzureApiObserver(){}

    private static string Ts()
        => DateTimeOffset.Now.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz");

    /// <summary>
    /// Baut die finale Log-Nachricht inklusive SubSource-Tag und
    /// Exception-Information (falls vorhanden).
    /// </summary>
    private static string BuildMessage(string message, Exception? exception, string? subSource)
    {
        // SubSource als Tag vorne
        if (!string.IsNullOrWhiteSpace(subSource))
        {
            message = $"[{subSource}] {message}";
        }

        // Exception anhängen, falls vorhanden
        if (exception is not null)
        {
            message = $"{message} Exception={exception}";
        }

        return message;
    }

    /// <summary>
    /// Schreibt eine farbige Logzeile mit Level, Kind, TenantId und RequestId:
    /// <code>
    /// yyyy-MM-ddTHH:mm:ss.fffzzz | Level | Kind | TenantId | RequestId | Nachricht
    /// </code>
    /// Fehlende TenantId/RequestId werden als "-" dargestellt.
    /// </summary>
    private static void WriteColoredLine(
        string       level,
        string       kind,
        string       message,
        ConsoleColor color,
        string?      tenantId,
        string?      requestId)
    {
        lock (_sync)
        {
            var old = Console.ForegroundColor;
            Console.ForegroundColor = color;

            var tenantText  = (tenantId ?? "-").PadRight(36);
            var requestText = (requestId ?? "-").PadRight(36);
            var levelText   = level.PadRight(AzureApiLogDisplay.LevelWidth);
            var kindText    = kind.PadRight(AzureApiLogDisplay.KindWidth);

            Console.WriteLine(
                $"{Ts()} | {levelText} | {kindText} | {tenantText} | {requestText} | {message}");

            Console.ForegroundColor = old;
        }
    }

    /// <inheritdoc />
    public void Log(
        AzureApiLogLevel     level,
        AzureApiLogEventKind kind,
        string               message,
        string?              requestId = null,
        Exception?           exception = null,
        string?              subSource = null,
        string?              tenantId  = null)
    {
        var levelText = AzureApiLogDisplay.GetLevelText(level);
        var kindText  = AzureApiLogDisplay.GetKindText(kind);
        var color     = AzureApiLogDisplay.GetConsoleColor(level);

        var finalMessage = BuildMessage(message, exception, subSource);

        WriteColoredLine(levelText, kindText, finalMessage, color, tenantId, requestId);
    }
}