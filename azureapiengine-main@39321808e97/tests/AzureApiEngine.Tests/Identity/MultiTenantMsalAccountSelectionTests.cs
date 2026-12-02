using System;
using AzureApiEngine;
using Microsoft.Identity.Client;
using NSubstitute;
using System.Threading.Tasks;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

public sealed class MultiTenantMsalAccountSelectionTests
{
    [Fact]
    public async Task AcquireInteractiveAsync_RejectsLoginHintWithForcedSelection()
    {
        var provider = new MultiTenantMsalProvider();

        await Assert.ThrowsAsync<ArgumentException>(() =>
            provider.AcquireInteractiveAsync(
                "00000000-0000-0000-0000-000000000001",
                new[] { "https://graph.microsoft.com/.default" },
                "14d82eec-204b-4c2f-b7e8-296a70dab67e",
                redirectUri: null,
                loginHint: "account@member.example.com",
                forceAccountSelection: true));
    }

    [Fact]
    public void SelectCachedAccount_ForceSelection_IgnoresFirstCachedAccount()
    {
        var member2 = Substitute.For<IAccount>();
        member2.Username.Returns("AdeleV@M365x61557987.OnMicrosoft.com");

        var selected = MultiTenantMsalProvider.SelectCachedAccount(
            new[] { member2 },
            loginHint: null,
            forceAccountSelection: true);

        Assert.Null(selected);
    }

    [Fact]
    public void SelectCachedAccount_LoginHint_UsesOnlyMatchingAccount()
    {
        var member2 = Substitute.For<IAccount>();
        member2.Username.Returns("AdeleV@M365x61557987.OnMicrosoft.com");
        var member1 = Substitute.For<IAccount>();
        member1.Username.Returns("admin@m365b494960.onmicrosoft.com");

        var selected = MultiTenantMsalProvider.SelectCachedAccount(
            new[] { member2, member1 },
            loginHint: member1.Username,
            forceAccountSelection: false);

        Assert.Same(member1, selected);
    }

    [Fact]
    public void SelectCachedAccount_NoHint_PreservesExistingSameTenantDefault()
    {
        var sameTenant = Substitute.For<IAccount>();
        sameTenant.Username.Returns("admin@member.example.com");

        var selected = MultiTenantMsalProvider.SelectCachedAccount(
            new[] { sameTenant },
            loginHint: null,
            forceAccountSelection: false);

        Assert.Same(sameTenant, selected);
    }
}
