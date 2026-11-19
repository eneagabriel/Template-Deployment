using System;
using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Wartet, bis alle zu einem <see cref="RequestHandle"/> gehörenden Requests abgeschlossen sind,
/// und gibt alle Ergebnisse aus.
/// </summary>
[Cmdlet(VerbsLifecycle.Wait, "AzureApiResult")]
[OutputType(typeof(AzureApiResult))]
public sealed class WaitAzureApiResultCommand : PSCmdlet
{
    private readonly CancellationTokenSource _stoppingCts = new();

    /// <summary>
    /// RequestHandle, dessen Ergebnisse abgewartet werden sollen.
    /// </summary>
    [Parameter(Mandatory = true)]
    [ValidateNotNull]
    public RequestHandle Handle { get; set; } = null!;

    /// <summary>
    /// Timeout in Sekunden (Standard: 60).
    /// </summary>
    [Parameter(HelpMessage = "Timeout in Sekunden (default: 60)")]
    [ValidateRange(1, 600)]
    public int TimeoutSeconds { get; set; } = 60;

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _stoppingCts.Cancel();

    /// <summary>
    /// Wartet auf Completion des Handles und schreibt alle Ergebnisse in den Output.
    /// </summary>
    protected override void ProcessRecord()
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(_stoppingCts.Token);
        cts.CancelAfter(TimeSpan.FromSeconds(TimeoutSeconds));

        var results = Handle.WaitForCompletionAsync(cts.Token).GetAwaiter().GetResult();
        foreach (var r in results)
            WriteObject(r);
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _stoppingCts.Dispose();
}