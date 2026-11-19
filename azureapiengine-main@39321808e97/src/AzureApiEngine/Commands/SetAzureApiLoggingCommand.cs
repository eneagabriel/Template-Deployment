using System.Linq;
using System.Management.Automation;
using System.Reflection;
using AzureApiEngine.Logging;

namespace AzureApiEngine.Commands;

/// <summary>
/// Konfiguriert Logging-Ziele und Loglevel der <see cref="AzureApiEngine"/> zur Laufzeit.
/// </summary>
/// <remarks>
/// <list type="bullet">
///   <item><description>
///     <c>-EnableConsole</c> – Logging auf die Konsole via
///     <see cref="ConsoleAzureApiObserver"/>.
///   </description></item>
///   <item><description>
///     <c>-EnablePsLogger</c> – Logging in eine <see cref="QueueAzureApiObserver"/>-Queue
///     für PowerShell (Events können über <c>$obs.Events.GetConsumingEnumerable()</c>
///     konsumiert werden).
///   </description></item>
///   <item><description>
///     <c>-EnableFile</c> – Logging in eine Datei via <see cref="FileAzureApiObserver"/>.
///     Über <see cref="LogFilePath"/>, <see cref="LogFileMaxBytes"/> und
///     <see cref="LogFileMaxRolls"/> kann Rolling konfiguriert werden.
///   </description></item>
/// </list>
/// <para>
/// Wenn keiner der Schalter gesetzt ist oder <see cref="Level"/> auf <c>None</c>
/// steht, wird Logging deaktiviert.
/// </para>
/// </remarks>
[Cmdlet(VerbsCommon.Set, "AzureApiLogging")]
[OutputType(typeof(QueueAzureApiObserver))]
public sealed class SetAzureApiLoggingCommand : PSCmdlet
{
    /// <summary>
    /// Engine, deren Logging konfiguriert werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Aktiviert Logging auf die Konsole mittels <see cref="ConsoleAzureApiObserver"/>.
    /// </summary>
    [Parameter(HelpMessage = "Console-Logging aktivieren")]
    public SwitchParameter EnableConsole { get; set; }

    /// <summary>
    /// Aktiviert Logging in eine Queue mittels <see cref="QueueAzureApiObserver"/>.
    /// </summary>
    [Parameter(HelpMessage = "PSLogger (QueueAzureApiObserver) aktivieren")]
    public SwitchParameter EnablePsLogger { get; set; }

    /// <summary>
    /// Aktiviert Datei-Logging mittels <see cref="FileAzureApiObserver"/>.
    /// </summary>
    [Parameter(HelpMessage = "File-Logging aktivieren")]
    public SwitchParameter EnableFile { get; set; }

    /// <summary>
    /// Pfad für die Log-Datei, z.B. <c>C:\Logs\AzureApiEngine.log</c>.
    /// Wird nur ausgewertet, wenn <see cref="EnableFile"/> gesetzt ist.
    /// </summary>
    [Parameter(HelpMessage = "Pfad für Log-Datei (z.B. C:\\Logs\\AzureApiEngine.log)")]
    public string? LogFilePath { get; set; }

    /// <summary>
    /// Maximale Dateigröße in Bytes vor Rolling (Default: 10 MB).
    /// 0 oder kleiner bedeutet: kein Rolling (Datei wächst unendlich).
    /// Wird nur ausgewertet, wenn <see cref="EnableFile"/> gesetzt ist.
    /// </summary>
    [Parameter(HelpMessage = "Maximale Dateigröße in Bytes vor Rolling (default: 10MB, 0=kein Rolling)")]
    public long LogFileMaxBytes { get; set; } = 10L * 1024 * 1024;

    /// <summary>
    /// Anzahl der Rolling-Dateien, die gehalten werden sollen (Default: 5).
    /// Wird nur ausgewertet, wenn <see cref="EnableFile"/> gesetzt ist und
    /// <see cref="LogFileMaxBytes"/> &gt; 0.
    /// </summary>
    [Parameter(HelpMessage = "Anzahl Rolling-Dateien (default: 5)")]
    public int LogFileMaxRolls { get; set; } = 5;

    /// <summary>
    /// Minimaler Loglevel:
    /// Trace, Debug, Information, Warning, Error, Critical oder None.
    /// </summary>
    [Parameter(Mandatory = false)]
    [ValidateSet("Trace", "Debug", "Information", "Warning", "Error", "Critical", "None", IgnoreCase = true)]
    public string Level { get; set; } = "Information";

    /// <summary>
    /// Erstellt aus den gewählten Zielen einen kombinierten Observer,
    /// wrappt ihn mit einem Loglevel-Filter und hängt ihn an die Engine an.
    /// </summary>
    protected override void ProcessRecord()
    {
        AzureApiLogLevel minLevel = Level.ToLowerInvariant() switch
        {
            "trace"       => AzureApiLogLevel.Trace,
            "debug"       => AzureApiLogLevel.Debug,
            "information" => AzureApiLogLevel.Information,
            "warning"     => AzureApiLogLevel.Warning,
            "error"       => AzureApiLogLevel.Error,
            "critical"    => AzureApiLogLevel.Critical,
            "none"        => AzureApiLogLevel.None,
            _             => AzureApiLogLevel.Information
        };

        if (minLevel == AzureApiLogLevel.None ||
            (!EnableConsole.IsPresent && !EnablePsLogger.IsPresent && !EnableFile.IsPresent))
        {
            Engine.DetachObserver();
            WriteVerbose("AzureApiEngine: Logging disabled (no targets or Level=None).");
            return;
        }

        var observers = new System.Collections.Generic.List<IAzureApiObserver>();
        QueueAzureApiObserver? queueObserver = null;

        if (EnableConsole.IsPresent)
        {
            observers.Add(new ConsoleAzureApiObserver());
        }

        if (EnablePsLogger.IsPresent)
        {
            var qo = new QueueAzureApiObserver();
            observers.Add(qo);
            queueObserver = qo;
        }

        if (EnableFile.IsPresent)
        {
            if (string.IsNullOrWhiteSpace(LogFilePath))
            {
                throw new PSArgumentException(
                    "-LogFilePath must be specified when -EnableFile is used.",
                    nameof(LogFilePath));
            }

            // Basisverzeichnis: Ordner der AzureApiEngine-Assembly
            var assemblyLocation = Assembly.GetAssembly(typeof(SetAzureApiLoggingCommand))?.Location;
            var assemblyDir      = !string.IsNullOrWhiteSpace(assemblyLocation)
                ? Path.GetDirectoryName(assemblyLocation)
                : Directory.GetCurrentDirectory();

            string fullPath = Path.IsPathRooted(LogFilePath!)
                ? LogFilePath!
                : Path.Combine(assemblyDir!, LogFilePath!);

            observers.Add(new FileAzureApiObserver(
                fullPath,
                maxBytes: LogFileMaxBytes,
                maxRolls: LogFileMaxRolls));
        }

        if (observers.Count == 0)
        {
            Engine.DetachObserver();
            WriteVerbose("AzureApiEngine: Logging disabled (no targets selected).");
            return;
        }

        IAzureApiObserver baseObserver = observers.Count switch
        {
            1 => observers[0],
            _ => new CompositeAzureApiObserver(observers.ToArray())
        };

        var filtered = new LogLevelAzureApiObserver(baseObserver, minLevel);
        Engine.AttachObserver(filtered);

        var enabledTargets = string.Join(", ",
            new[]
            {
                EnableConsole.IsPresent  ? "Console"  : null,
                EnablePsLogger.IsPresent ? "PsLogger" : null,
                EnableFile.IsPresent     ? "File"     : null
            }.Where(x => x is not null));

        WriteVerbose($"AzureApiEngine: Logging targets set to [{enabledTargets}], Level={Level}.");

        if (queueObserver is not null)
            WriteObject(queueObserver);
    }
}