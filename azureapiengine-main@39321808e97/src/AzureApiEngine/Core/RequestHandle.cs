using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace AzureApiEngine;

/// <summary>
/// Repräsentiert einen Root-Request (ParentRequestId) aus Sicht des Aufrufers
/// und kapselt alle zugehörigen Ergebnisse (Root + Paging + Retries).
/// </summary>
/// <remarks>
/// <para>
/// Ein <see cref="RequestHandle"/> wird von der <see cref="AzureApiEngine"/> erzeugt,
/// wenn ein Root-Request enqueued wird (z. B. durch <c>Add-AzureApiRequest -PassThru</c>
/// oder über die interne <see cref="AzureApiEngine.EnqueueRoot(AzureApiRequestOptions,System.Threading.CancellationToken)"/>-API).
/// </para>
/// <para>
/// Er bietet drei zentrale Fähigkeiten:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Asynchrones Streaming aller Ergebnisse einer Request-Gruppe über
///     <see cref="ReadResultsAsync(System.Threading.CancellationToken)"/>.
///   </description></item>
///   <item><description>
///     Warten auf die vollständige Abarbeitung der Request-Gruppe und Rückgabe
///     aller Ergebnisse als Liste über <see cref="WaitForCompletionAsync(System.Threading.CancellationToken)"/>.
///   </description></item>
///   <item><description>
///     Einsicht in den aktuellen Fortschritt über <see cref="PendingCount"/>,
///     d. h. wie viele Requests für diese ParentRequestId aktuell noch in Arbeit sind.
///   </description></item>
/// </list>
/// <para>
/// Die Engine erzeugt für jeden Root-Request eine logische ParentRequestId.
/// Alle dazugehörigen Folge-Requests (z. B. Paging/Nächstlinks) und deren Retries
/// werden der gleichen ParentRequestId zugeordnet. Ein <see cref="RequestHandle"/>
/// repräsentiert genau diese Gruppe.
/// </para>
/// </remarks>
public sealed class RequestHandle
{
    /// <summary>
    /// ParentRequestId des Root-Requests, den dieser Handle repräsentiert.
    /// Alle Folge-Requests (Paging, Retries) teilen sich diese ParentRequestId.
    /// </summary>
    public string ParentRequestId { get; }

    /// <summary>
    /// Zugehörige Engine-Instanz, über die weitere Operationen
    /// (Streaming, Completion-Abfrage, PendingCount) koordiniert werden.
    /// </summary>
    internal AzureApiEngine Engine { get; }

    /// <summary>
    /// Gibt an, ob Ergebnisse für diese ParentRequestId in die globale
    /// Result-Queue der Engine geschrieben werden oder ausschließlich im
    /// <see cref="ParentTracker"/> gehalten werden.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Dieses Flag wird intern beim Enqueue gesetzt:
    /// </para>
    /// <list type="bullet">
    ///   <item><description>
    ///     <c>false</c> – Ergebnisse werden zusätzlich in die globale Result-Queue
    ///     geschrieben und können z. B. mit <c>Get-AzureApiResult</c> gelesen werden.
    ///   </description></item>
    ///   <item><description>
    ///     <c>true</c> – Ergebnisse sind nur über diesen Handle erreichbar (z. B. für
    ///     <c>Add-AzureApiRequest -PassThru</c> ohne globale Queue-Nutzung).
    ///   </description></item>
    /// </list>
    /// <para>
    /// Für die meisten Aufruferszenarien ist dieser Wert eine interne Implementation-Detail
    /// und muss nicht beachtet werden; Streaming und Completion funktionieren in
    /// beiden Fällen über die Methoden dieses Handles.
    /// </para>
    /// </remarks>
    internal bool SkipGlobalResultQueue { get; }

    /// <summary>
    /// Erstellt einen neuen <see cref="RequestHandle"/> für eine gegebene ParentRequestId.
    /// </summary>
    /// <param name="parentRequestId">ParentRequestId der Request-Gruppe.</param>
    /// <param name="engine">Zugehörige Engine-Instanz.</param>
    /// <param name="skipGlobalResultQueue">
    /// Wenn <c>true</c>, werden Ergebnisse dieser Request-Gruppe nicht in die globale Result-Queue
    /// geschrieben, sondern ausschließlich im <see cref="ParentTracker"/> verwaltet.
    /// </param>
    internal RequestHandle(string parentRequestId, AzureApiEngine engine, bool skipGlobalResultQueue = false)
    {
        ParentRequestId       = parentRequestId;
        Engine                = engine;
        SkipGlobalResultQueue = skipGlobalResultQueue;
    }

    /// <summary>
    /// Streamt alle Ergebnisse, die zu dieser ParentRequestId gehören
    /// (Root-Request, Paging-Folge-Requests und alle Retries).
    /// </summary>
    /// <param name="ct">CancellationToken für den Stream.</param>
    /// <returns>
    /// Ein asynchroner Stream von <see cref="AzureApiResult"/>-Instanzen in der
    /// Reihenfolge ihres Abschlusses.
    /// </returns>
    /// <remarks>
    /// <para>
    /// Diese Methode ist besonders nützlich in Hosts, die asynchrone Streams gut unterstützen
    /// (z. B. C# <c>await foreach</c>). In PowerShell kann stattdessen typischerweise
    /// <see cref="WaitForCompletionAsync(System.Threading.CancellationToken)"/> bzw. das
    /// Cmdlet <c>Wait-AzureApiResult</c> genutzt werden.
    /// </para>
    /// </remarks>
    public IAsyncEnumerable<AzureApiResult> ReadResultsAsync(CancellationToken ct = default)
        => Engine.ReadResultsForParentAsync(ParentRequestId, ct);

    /// <summary>
    /// Wartet, bis alle Requests der zugehörigen ParentRequestId abgeschlossen sind,
    /// und liefert alle Ergebnisse als Liste zurück.
    /// </summary>
    /// <param name="ct">CancellationToken für den Wartevorgang.</param>
    /// <returns>
    /// Eine Liste aller <see cref="AzureApiResult"/>-Instanzen dieser Request-Gruppe.
    /// Bei vorzeitigem Abbruch durch <paramref name="ct"/> wird eine
    /// <see cref="TaskCanceledException"/> bzw. <see cref="OperationCanceledException"/> geworfen.
    /// </returns>
    /// <remarks>
    /// <para>
    /// Diese Methode aggregiert Ergebnisse aus:
    /// </para>
    /// <list type="bullet">
    ///   <item><description>dem ursprünglichen Root-Request,</description></item>
    ///   <item><description>allen automatisch ausgelösten Paging-Requests (NextLink),</description></item>
    ///   <item><description>und allen Retries, die im Rahmen der konfigurierten Retry-Policy durchgeführt wurden.</description></item>
    /// </list>
    /// <para>
    /// Sie entspricht dem Verhalten des Cmdlets <c>Wait-AzureApiResult</c>.
    /// </para>
    /// </remarks>
    public Task<IReadOnlyList<AzureApiResult>> WaitForCompletionAsync(
        CancellationToken ct = default)
        => Engine.WaitForParentCompletionAsync(ParentRequestId, ct);

    /// <summary>
    /// Gibt an, wie viele Requests für diese ParentRequestId aktuell noch in Arbeit sind.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Der Wert stammt aus dem internen <see cref="ParentTracker"/> der Engine und wird
    /// typischerweise in Szenarien verwendet, in denen der Fortschritt einer Request-Gruppe
    /// überwacht werden soll, während sie noch läuft.
    /// </para>
    /// <para>
    /// Nach Abschluss aller Requests (z. B. nach einem erfolgreichen
    /// <see cref="WaitForCompletionAsync(System.Threading.CancellationToken)"/>) sollte
    /// dieser Wert 0 sein.
    /// </para>
    /// </remarks>
    public int PendingCount => Engine.GetPendingCount(ParentRequestId);
}