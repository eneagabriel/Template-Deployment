using System.Management.Automation;

namespace AzureApiEngine.Commands;

/// <summary>
/// Gibt den aktuellen Zustand der Engine zurück (Queuegrößen, Metriken, CircuitBreaker).
/// Der Detaillierungsgrad wird über <see cref="AzureApiEngineOptions.DetailedStatus"/> gesteuert.
/// </summary>
[Cmdlet(VerbsCommon.Get, "AzureApiEngineStatus")]
[OutputType(typeof(AzureApiEngineStatus))]
public sealed class GetAzureApiEngineStatusCommand : PSCmdlet
{
    /// <summary>
    /// Engine, deren Status abgefragt werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Ruft <see cref="AzureApiEngine.GetStatus"/> auf und gibt das Ergebnis zurück.
    /// </summary>
    protected override void ProcessRecord()
        => WriteObject(Engine.GetStatus());
}