using System;
using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Stoppt die Engine kooperativ: schließt den RequestChannel und wartet auf die Worker.
/// Der ResultChannel bleibt offen; Ergebnisse können weiterhin gelesen werden.
/// </summary>
[Cmdlet(VerbsLifecycle.Stop, "AzureApiEngine")]
public sealed class StopAzureApiEngineCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>
    /// Engine, die gestoppt werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Maximale Wartezeit für laufende Requests (Sekunden, Standard: 60).
    /// </summary>
    [Parameter(HelpMessage = "Maximale Wartezeit für laufende Requests (Sekunden, default: 60)")]
    [ValidateRange(1, 600)]
    public int TimeoutSeconds { get; set; } = 60;

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Stoppt die Engine mit dem angegebenen Timeout.
    /// </summary>
    protected override void ProcessRecord()
    {
        WriteVerbose($"AzureApiEngine: Engine stopping (timeout: {TimeoutSeconds}s) …");
        Engine.StopAsync(TimeSpan.FromSeconds(TimeoutSeconds), _cts.Token)
              .GetAwaiter().GetResult();
        WriteVerbose("AzureApiEngine: Engine stopped. (Result queue remains open.)");
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}