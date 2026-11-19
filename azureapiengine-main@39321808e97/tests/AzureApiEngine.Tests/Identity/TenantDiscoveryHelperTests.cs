using System;
using System.Threading;
using System.Threading.Tasks;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests für <see cref="TenantDiscoveryHelper"/>.
/// </summary>
public class TenantDiscoveryHelperTests
{
    [Fact]
    public async Task TryResolveTenantIdFromDomainAsync_Returns_Null_For_Obvious_Invalid_Domain()
    {
        // Domain, die mit sehr hoher Wahrscheinlichkeit keine gültige AAD-Authority ist.
        const string invalidDomain = "this-domain-should-not-exist-123456789.example.invalid";

        var timeout = TimeSpan.FromSeconds(5);
        using var cts = new CancellationTokenSource(timeout);

        var result = await TenantDiscoveryHelper.TryResolveTenantIdFromDomainAsync(
            invalidDomain,
            timeout,
            cts.Token);

        // Erwartung: keine Exception, einfach null (nicht auflösbar).
        Assert.Null(result);
    }

    [Fact]
    public async Task TryResolveTenantIdFromDomainAsync_Throws_On_Empty_Domain()
    {
        var timeout = TimeSpan.FromSeconds(5);
        using var cts = new CancellationTokenSource(timeout);

        await Assert.ThrowsAsync<ArgumentException>(async () =>
        {
            await TenantDiscoveryHelper.TryResolveTenantIdFromDomainAsync(
                "",
                timeout,
                cts.Token);
        });
    }
}