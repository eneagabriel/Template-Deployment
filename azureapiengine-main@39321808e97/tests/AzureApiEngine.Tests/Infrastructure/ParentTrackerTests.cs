using System;
using System.Threading.Tasks;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Unit-Tests für <see cref="ParentTracker"/>.
/// Deckt Randfälle wie unbekannte RequestIds, mehrfaches AddResult und ForceComplete ab.
/// </summary>
public class ParentTrackerTests
{
    /// <summary>
    /// Randfall: AddResult für eine RequestId, die nie registriert wurde.
    /// Der Tracker sollte diese Id on-the-fly registrieren und PendingCount korrekt behandeln.
    /// </summary>
    [Fact]
    public void AddResult_Registriert_Unbekannte_RequestId_AdHoc()
    {
        var tracker = new ParentTracker("parent");

        Assert.Equal(0, tracker.PendingCount);

        var result = new AzureApiResult
        {
            ParentRequestId = "parent",
            RequestId       = "unknown",
            TenantId        = "tenant",
            Url             = "https://graph.microsoft.com/v1.0/users",
            Method          = "GET",
            Success         = true
        };

        var pendingAfter = tracker.AddResult(result);

        Assert.Equal(-1, pendingAfter); // von 0 auf -1, weil eine „fertige“ RequestId on-the-fly angelegt wurde
        Assert.Equal(-1, tracker.PendingCount);
    }

    /// <summary>
    /// Randfall: dieselbe RequestId wird mehrfach per AddResult abgeschlossen.
    /// Der Pending-Zähler darf nur beim ersten Abschluss dekrementiert werden.
    /// </summary>
    [Fact]
    public void AddResult_Fuer_Dieselbe_RequestId_Dekrementiert_Pending_Nur_Einmal()
    {
        var tracker = new ParentTracker("parent");

        tracker.RegisterRequest("r1");
        Assert.Equal(1, tracker.PendingCount);

        var r1a = new AzureApiResult { ParentRequestId = "parent", RequestId = "r1", Success = true };
        var pendingAfterFirst = tracker.AddResult(r1a);
        Assert.Equal(0, pendingAfterFirst);
        Assert.Equal(0, tracker.PendingCount);

        var r1b = new AzureApiResult { ParentRequestId = "parent", RequestId = "r1", Success = false };
        var pendingAfterSecond = tracker.AddResult(r1b);
        Assert.Equal(0, pendingAfterSecond);
        Assert.Equal(0, tracker.PendingCount);
    }

    /// <summary>
    /// Randfall: ForceComplete markiert alle vorhandenen Ergebnisse als Cancelled,
    /// setzt PendingCount auf 0 und liefert dieselbe Ergebnisliste über Completion zurück.
    /// </summary>
    [Fact]
    public async Task ForceComplete_Markiert_Ergebnisse_Als_Cancelled_Und_Leert_Pending()
    {
        var tracker = new ParentTracker("parent");

        tracker.RegisterRequest("r1");
        tracker.RegisterRequest("r2");
        Assert.Equal(2, tracker.PendingCount);

        var r1 = new AzureApiResult
        {
            ParentRequestId = "parent",
            RequestId       = "r1",
            Success         = true,
            Cancelled       = false
        };
        var r2 = new AzureApiResult
        {
            ParentRequestId = "parent",
            RequestId       = "r2",
            Success         = false,
            Cancelled       = false
        };

        tracker.AddResult(r1);
        tracker.AddResult(r2);

        Assert.Equal(0, tracker.PendingCount);

        tracker.ForceComplete();

        Assert.Equal(0, tracker.PendingCount);

        var results = await tracker.Completion;
        Assert.Equal(2, results.Count);
        Assert.All(results, r => Assert.True(r.Cancelled));
    }

    /// <summary>
    /// Randfall: Completion wird bereits vor ForceComplete abgewartet, während noch Pending vorhanden ist.
    /// ForceComplete muss dann den Task beenden, ohne Exception zu werfen.
    /// </summary>
    [Fact]
    public async Task ForceComplete_Beendet_Completion_Task_Auch_Bei_Aktiven_Pending()
    {
        var tracker = new ParentTracker("parent");

        tracker.RegisterRequest("r1");
        tracker.RegisterRequest("r2");
        Assert.Equal(2, tracker.PendingCount);

        var completionTask = tracker.Completion;

        tracker.ForceComplete();

        var results = await completionTask;
        Assert.Equal(0, tracker.PendingCount);
        Assert.All(results, r => Assert.True(r.Cancelled));
    }
}