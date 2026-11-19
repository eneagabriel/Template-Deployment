using System.Management.Automation;
using System.Threading;

namespace AzureApiEngine.Commands;

/// <summary>
/// Startet die Worker-Tasks der Engine.
/// Muss vor dem ersten Enqueue aufgerufen werden.
/// </summary>
[Cmdlet(VerbsLifecycle.Start, "AzureApiEngine")]
public sealed class StartAzureApiEngineCommand : PSCmdlet
{
    /// <summary>
    /// Engine, deren Worker gestartet werden sollen.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Startet die Engine, indem die Worker-Tasks initialisiert werden.
    /// </summary>
    protected override void ProcessRecord()
    {
        _ = Engine.StartAsync(CancellationToken.None);
        WriteVerbose("AzureApiEngine: Engine started.");
    }
}