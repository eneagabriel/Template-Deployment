using System.Management.Automation;

namespace AzureApiEngine.Commands;

/// <summary>
/// Holt verfügbare Ergebnisse aus der globalen Result-Queue (nicht blockierend).
/// Ohne -All: genau ein Ergebnis (oder nichts).
/// Mit -All: alle aktuell verfügbaren Ergebnisse.
/// </summary>
[Cmdlet(VerbsCommon.Get, "AzureApiResult")]
[OutputType(typeof(AzureApiResult))]
public sealed class GetAzureApiResultCommand : PSCmdlet
{
    /// <summary>Engine, aus der Ergebnisse gelesen werden sollen.</summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Wenn gesetzt, werden alle aktuell verfügbaren Ergebnisse zurückgegeben.
    /// </summary>
    [Parameter(HelpMessage = "Alle aktuell verfügbaren Ergebnisse zurückgeben")]
    public SwitchParameter All { get; set; }

    /// <summary>
    /// Liest ein oder alle verfügbaren Ergebnisse aus der Result-Queue.
    /// </summary>
    protected override void ProcessRecord()
    {
        if (All.IsPresent)
        {
            AzureApiResult? result;
            while ((result = Engine.TryReadNextResult()) is not null)
                WriteObject(result);
        }
        else
        {
            var result = Engine.TryReadNextResult();
            if (result is not null)
                WriteObject(result);
        }
    }
}