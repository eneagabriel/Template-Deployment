using System.Text.Json;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Tests für die DefaultAzureApiRoutingPolicy (Typen, Scopes & Graph-Version).
/// </summary>
public class DefaultAzureApiRoutingPolicyTests
{
    [Fact]
    public void Route_Returns_Arm_For_ManagementAzure()
    {
        var policy = new DefaultAzureApiRoutingPolicy();

        var route = policy.Route("https://management.azure.com/subscriptions/...");

        Assert.Equal("Arm", route.ApiType);
        Assert.True(route.IsArm);
        Assert.False(route.IsGraph);
        Assert.Equal("https://management.azure.com/.default", route.Scope);
        Assert.Null(route.GraphVersion);
    }

    [Fact]
    public void Route_Returns_Graph_Otherwise()
    {
        var policy = new DefaultAzureApiRoutingPolicy();

        var route = policy.Route("https://graph.microsoft.com/v1.0/users");

        Assert.Equal("Graph", route.ApiType);
        Assert.True(route.IsGraph);
        Assert.False(route.IsArm);
        Assert.Equal("https://graph.microsoft.com/.default", route.Scope);
        Assert.Equal("v1.0", route.GraphVersion);
    }

    [Fact]
    public void Route_IsGraph_Flag_Wird_Korrekt_Gesetzt()
    {
        var policy = new DefaultAzureApiRoutingPolicy();

        var graphRoute = policy.Route("https://graph.microsoft.com/v1.0/users");
        var armRoute   = policy.Route("https://management.azure.com/subscriptions/...");

        Assert.True(graphRoute.IsGraph);
        Assert.False(graphRoute.IsArm);

        Assert.False(armRoute.IsGraph);
        Assert.True(armRoute.IsArm);
    }

    [Fact]
    public void Route_GetGraphVersion_Detektiert_Beta()
    {
        var policy = new DefaultAzureApiRoutingPolicy();

        var betaRoute = policy.Route("https://graph.microsoft.com/beta/users");
        var v1Route   = policy.Route("https://graph.microsoft.com/v1.0/users");

        Assert.Equal("beta", betaRoute.GraphVersion);
        Assert.Equal("v1.0", v1Route.GraphVersion);
    }

    [Fact]
    public void Route_GetScopeForType_Returns_Correct_Scopes()
    {
        var policy = new DefaultAzureApiRoutingPolicy();

        var graphRoute = policy.Route("https://graph.microsoft.com/v1.0/users");
        var armRoute   = policy.Route("https://management.azure.com/subscriptions/...");

        Assert.Equal("https://graph.microsoft.com/.default", graphRoute.Scope);
        Assert.Equal("https://management.azure.com/.default", armRoute.Scope);
    }
}

/// <summary>
/// Tests für den ResponseParsingHelper (Fehlerzusammenfassung).
/// </summary>
public class ResponseParsingHelperTests
{
    [Fact]
    public void TryExtractErrorSummaryLight_Parses_Code_And_Message()
    {
        const string json = @"{
          ""error"": {
            ""code"": ""Request_ResourceNotFound"",
            ""message"": ""Resource could not be found.""
          }
        }";

        using var doc = JsonDocument.Parse(json);
        var summary   = ResponseParsingHelper.TryExtractErrorSummaryLight(doc.RootElement);

        Assert.Equal("Request_ResourceNotFound: Resource could not be found.", summary);
    }

    [Fact]
    public void TryExtractErrorSummaryFull_Parses_Code_And_Message()
    {
        const string json = @"{
          ""error"": {
            ""code"": ""BadRequest"",
            ""message"": ""Invalid request.""
          }
        }";

        using var doc = JsonDocument.Parse(json);
        var summary   = ResponseParsingHelper.TryExtractErrorSummaryFull(doc.RootElement);

        Assert.Equal("BadRequest: Invalid request.", summary);
    }
}