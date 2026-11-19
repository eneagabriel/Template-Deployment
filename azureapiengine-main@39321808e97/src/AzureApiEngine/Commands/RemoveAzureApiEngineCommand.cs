using System.Management.Automation;

namespace AzureApiEngine.Commands;

/// <summary>
/// Disposed eine <see cref="AzureApiEngine"/>-Instanz
/// und gibt alle Ressourcen frei.
/// </summary>
[Cmdlet(VerbsCommon.Remove, "AzureApiEngine")]
public sealed class RemoveAzureApiEngineCommand : PSCmdlet
{
    /// <summary>
    /// Engine, die disposed werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Ruft <see cref="AzureApiEngine.Dispose"/> auf und gibt Ressourcen frei.
    /// </summary>
    protected override void ProcessRecord()
    {
        Engine.Dispose();
        WriteVerbose("AzureApiEngine: Engine disposed.");
    }
}
