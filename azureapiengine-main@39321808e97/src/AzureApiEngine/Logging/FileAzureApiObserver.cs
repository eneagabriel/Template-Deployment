using System;
using System.Collections.Concurrent;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine.Logging;

/// <summary>
/// Observer, der Logs in eine Datei schreibt (optional mit Rolling nach Dateigröße).
/// Nutzt einen Hintergrund-Writer-Task und eine BlockingCollection als Puffer,
/// um Logging-Aufrufe nicht zu blockieren und I/O von den Worker-Threads zu entkoppeln.
/// </summary>
/// <remarks>
/// <para>
/// Eigenschaften:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Thread-sicher für beliebig viele Producer (Log-Aufrufe) und einen Consumer (Writer-Task).
///   </description></item>
///   <item><description>
///     Optionales Rolling nach Dateigröße mit konfigurierbarer Anzahl an Roll-Dateien.
///   </description></item>
///   <item><description>
///     Pufferung im Speicher über eine <see cref="BlockingCollection{T}"/>; bei vollem Puffer
///     blockieren Log-Aufrufer kurz, bis der Writer aufholt.
///   </description></item>
///   <item><description>
///     Relative Pfade für den Log-Dateinamen werden relativ zum Ordner der
///     AzureApiEngine-Assembly aufgelöst.
///   </description></item>
/// </list>
/// </remarks>
public sealed class FileAzureApiObserver : IAzureApiObserver, IDisposable
{
    private readonly string _basePath;
    private readonly long   _maxBytes;
    private readonly int    _maxRolls;
    private readonly BlockingCollection<string> _queue;
    private readonly CancellationTokenSource _cts = new();
    private readonly Task _writerTask;

    private readonly object _fileSync = new();
    private FileStream?   _currentStream;
    private StreamWriter? _currentWriter;
    private long          _currentBytes;

    /// <summary>
    /// Erstellt einen neuen <see cref="FileAzureApiObserver"/>.
    /// </summary>
    /// <param name="filePath">
    /// Basis-Dateipfad (z.B. C:\Logs\AzureApiEngine.log).
    /// Relative Pfade werden relativ zum Ordner der AzureApiEngine-Assembly aufgelöst.
    /// Rolling-Dateien erhalten Suffixe wie ".1", ".2" usw.
    /// </param>
    /// <param name="maxBytes">
    /// Maximale Dateigröße in Bytes, bevor gerollt wird (Default: 10MB).
    /// 0 oder kleiner bedeutet: kein Rolling, unendliches Wachstum.
    /// </param>
    /// <param name="maxRolls">
    /// Anzahl der Roll-Dateien, die gehalten werden sollen (Default: 5).
    /// Nur relevant, wenn <paramref name="maxBytes"/> &gt; 0 ist.
    /// </param>
    /// <param name="queueCapacity">
    /// Maximale Anzahl gepufferter Logzeilen im Speicher (Default: 10_000).
    /// Bei Überlauf blockieren Producer, bis der Writer aufholt.
    /// </param>
    public FileAzureApiObserver(
        string filePath,
        long   maxBytes      = 10L * 1024 * 1024,
        int    maxRolls      = 5,
        int    queueCapacity = 10_000)
    {
        if (string.IsNullOrWhiteSpace(filePath))
            throw new ArgumentException("filePath must not be null or empty.", nameof(filePath));
        if (maxRolls < 1) maxRolls = 1;
        if (queueCapacity <= 0) queueCapacity = 1000;

        // Basisverzeichnis: Ordner der AzureApiEngine-Assembly
        var assemblyLocation = Assembly.GetAssembly(typeof(FileAzureApiObserver))?.Location;
        var assemblyDir      = !string.IsNullOrWhiteSpace(assemblyLocation)
            ? Path.GetDirectoryName(assemblyLocation)
            : Directory.GetCurrentDirectory();

        string fullPath = Path.IsPathRooted(filePath)
            ? filePath
            : Path.Combine(assemblyDir!, filePath);

        _basePath = Path.GetFullPath(fullPath);
        _maxBytes = maxBytes;
        _maxRolls = maxRolls;

        _queue = new BlockingCollection<string>(queueCapacity);

        OpenCurrentFile();

        _writerTask = Task.Run(WriterLoop, _cts.Token);
    }

    /// <summary>
    /// Öffnet (oder erstellt) die aktuelle Log-Datei und initialisiert Stream/Writer.
    /// </summary>
    private void OpenCurrentFile()
    {
        lock (_fileSync)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_basePath)!);

            _currentStream?.Dispose();
            _currentWriter?.Dispose();

            _currentStream = new FileStream(
                _basePath,
                FileMode.Append,
                FileAccess.Write,
                FileShare.ReadWrite,
                bufferSize: 64 * 1024,
                options: FileOptions.Asynchronous | FileOptions.WriteThrough);

            _currentWriter = new StreamWriter(
                _currentStream,
                new UTF8Encoding(encoderShouldEmitUTF8Identifier: false),
                bufferSize: 64 * 1024)
            {
                AutoFlush = false
            };

            _currentBytes = _currentStream.Length;
        }
    }

    /// <summary>
    /// Führt bei Bedarf ein Rolling der Log-Datei durch, basierend auf <see cref="_maxBytes"/>.
    /// </summary>
    private void RollIfNeeded()
    {
        if (_maxBytes <= 0)
            return;

        if (_currentBytes < _maxBytes)
            return;

        lock (_fileSync)
        {
            if (_currentBytes < _maxBytes)
                return;

            _currentWriter?.Flush();
            _currentWriter?.Dispose();
            _currentStream?.Dispose();

            // Rolling:
            // base.log.(maxRolls) -> gelöscht,
            // base.log.(maxRolls-1) -> base.log.maxRolls, ..., base.log -> base.log.1
            for (int i = _maxRolls; i >= 1; i--)
            {
                var src = i == 1 ? _basePath : $"{_basePath}.{i - 1}";
                var dst = $"{_basePath}.{i}";

                if (File.Exists(src))
                {
                    try
                    {
                        File.Copy(src, dst, overwrite: true);
                    }
                    catch
                    {
                        // Rolling-Fehler sollen Logging nicht komplett stoppen.
                    }
                }
            }

            try
            {
                File.Delete(_basePath);
            }
            catch
            {
            }

            OpenCurrentFile();
        }
    }

    /// <summary>
    /// Hintergrund-Writer-Loop: liest Logzeilen aus der Queue und schreibt sie in die Datei.
    /// </summary>
    private async Task WriterLoop()
    {
        try
        {
            foreach (var line in _queue.GetConsumingEnumerable(_cts.Token))
            {
                try
                {
                    RollIfNeeded();

                    lock (_fileSync)
                    {
                        _currentWriter!.WriteLine(line);
                        _currentBytes += Encoding.UTF8.GetByteCount(line) + Environment.NewLine.Length;
                    }
                }
                catch
                {
                    // Fehler beim Schreiben sollen die Engine nicht beenden.
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            lock (_fileSync)
            {
                try
                {
                    _currentWriter?.Flush();
                }
                catch
                {
                }

                _currentWriter?.Dispose();
                _currentStream?.Dispose();
            }
        }

        await Task.CompletedTask;
    }

    /// <summary>
    /// Erzeugt einen Zeitstempel für Logzeilen.
    /// </summary>
    private static string FormatTimestamp()
        => DateTimeOffset.Now.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz");

    /// <summary>
    /// Baut die finale Log-Nachricht inklusive SubSource-Tag und Exception-Text.
    /// RequestId wird nicht in die Nachricht eingemischt, da sie als eigene Spalte
    /// ausgegeben wird.
    /// </summary>
    private static string BuildMessage(string message, Exception? exception, string? subSource)
    {
        // SubSource als Tag
        if (!string.IsNullOrWhiteSpace(subSource))
            message = $"[{subSource}] {message}";

        // Exception anhängen
        if (exception is not null)
            message = $"{message} Exception={exception}";

        return message;
    }

    /// <summary>
    /// Baut die komplette Logzeile im Format:
    /// <code>
    /// ts | level | kind | tenant | request | message
    /// </code>
    /// Fehlende TenantId/RequestId werden als "-" dargestellt.
    /// </summary>
    private static string BuildLine(
        string ts,
        string levelText,
        string kindText,
        string message,
        string? tenantId,
        string? requestId)
    {
        var tenantText       = (tenantId ?? "-").PadRight(36);
        var requestText      = (requestId ?? "-").PadRight(36);
        var paddedLevelText  = levelText.PadRight(AzureApiLogDisplay.LevelWidth);
        var paddedKindText   = kindText.PadRight(AzureApiLogDisplay.KindWidth);

        return $"{ts} | {paddedLevelText} | {paddedKindText} | {tenantText} | {requestText} | {message}";
    }

    /// <summary>
    /// Fügt eine neue Logzeile in die interne Queue ein. Die tatsächliche I/O erfolgt
    /// asynchron im Hintergrund-Writer-Task.
    /// </summary>
    /// <param name="level">Loglevel des Events.</param>
    /// <param name="kind">Art des Events.</param>
    /// <param name="message">Log-Nachricht.</param>
    /// <param name="requestId">Optionale RequestId.</param>
    /// <param name="exception">Optionale Exception.</param>
    /// <param name="subSource">Optionale feinere Quelle (z.B. "Worker-3").</param>
    /// <param name="tenantId">Optionale TenantId (GUID-String).</param>
    public void Log(
        AzureApiLogLevel     level,
        AzureApiLogEventKind kind,
        string               message,
        string?              requestId = null,
        Exception?           exception = null,
        string?              subSource = null,
        string?              tenantId  = null)
    {
        var finalMessage = BuildMessage(message, exception, subSource);

        var ts        = FormatTimestamp();
        var levelText = AzureApiLogDisplay.GetLevelText(level);
        var kindText  = AzureApiLogDisplay.GetKindText(kind);
        var line      = BuildLine(ts, levelText, kindText, finalMessage, tenantId, requestId);

        try
        {
            _queue.Add(line, _cts.Token);
        }
        catch
        {
            // Bei Cancel/Dispose oder abgebrochenem Token ignorieren wir das Event.
        }
    }

    /// <summary>
    /// Markiert den Observer als beendet, schließt die Queue und wartet kurz auf den
    /// Hintergrund-Writer. Danach werden Streams freigegeben.
    /// </summary>
    public void Dispose()
    {
        _cts.Cancel();
        _queue.CompleteAdding();

        try
        {
            _writerTask.Wait(TimeSpan.FromSeconds(5));
        }
        catch
        {
        }

        _cts.Dispose();
        _queue.Dispose();
    }
}