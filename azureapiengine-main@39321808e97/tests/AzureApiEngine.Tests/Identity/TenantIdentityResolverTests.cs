using System;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests.Identity;

/// <summary>
/// Tests für <see cref="TenantIdentityResolver"/> (Normalisierung von Tenant-Input).
/// </summary>
public class TenantIdentityResolverTests
{
    private readonly TenantIdentityResolver _resolver = new();

    [Theory]
    [InlineData("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")]
    [InlineData("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")]
    public void Resolve_Guid_Input_Setzt_Nur_TenantId(string input)
    {
        var identity = _resolver.Resolve(input);

        Assert.NotNull(identity);
        Assert.True(identity.TenantId.HasValue);
        Assert.Equal(Guid.Parse(input).ToString("D"), identity.TenantId.Value.ToString("D"));

        // Für GUID-Input wird keine synthetische Domäne mehr erzeugt,
        // solange keine verlässliche Domäne bekannt ist.
        Assert.Null(identity.TenantDomain);
        Assert.Equal(input, identity.Input);
    }

    [Theory]
    [InlineData("contoso.com")]
    [InlineData("contoso.onmicrosoft.com")]
    public void Resolve_Domain_Input_Setzt_Domain_Als_TenantDomain(string domain)
    {
        var identity = _resolver.Resolve(domain);

        Assert.NotNull(identity);
        Assert.Null(identity.TenantId);
        Assert.Equal(domain, identity.TenantDomain);
        Assert.Equal(domain, identity.Input);
    }

    [Theory]
    [InlineData("contoso", "contoso.onmicrosoft.com")]
    [InlineData("mytenant", "mytenant.onmicrosoft.com")]
    public void Resolve_Name_Input_Haengt_Onmicrosoft_Suffix_An(string input, string expectedDomain)
    {
        var identity = _resolver.Resolve(input);

        Assert.NotNull(identity);
        Assert.Null(identity.TenantId);
        Assert.Equal(expectedDomain, identity.TenantDomain);
        Assert.Equal(input, identity.Input);
    }

    [Fact]
    public void Resolve_Throws_On_Empty_Input()
    {
        Assert.Throws<ArgumentException>(() => _resolver.Resolve(""));
        Assert.Throws<ArgumentException>(() => _resolver.Resolve("   "));
    }

    /// <summary>
    /// Randfall: TryResolveFromCache für eine Domain, die zuvor über RegisterMapping
    /// eingetragen wurde, liefert eine TenantIdentity mit TenantId und Domain.
    /// </summary>
    [Fact]
    public void TryResolveFromCache_Fuer_Registrierte_Domain_Liefert_TenantIdentity()
    {
        var tid = Guid.NewGuid();
        _resolver.RegisterMapping(tid, "contoso.com");

        var identity = _resolver.TryResolveFromCache("contoso.com");

        Assert.NotNull(identity);
        Assert.Equal(tid, identity!.TenantId);
        Assert.Equal("contoso.com", identity.TenantDomain);
        Assert.Equal("contoso.com", identity.Input);
    }

    /// <summary>
    /// Randfall: RegisterMapping mit mehreren Domains für dieselbe TenantId.
    /// Die erste Domain bleibt die „bevorzugte“ Domain im TenantId→Domain-Mapping.
    /// </summary>
    [Fact]
    public void RegisterMapping_Ueberschreibt_Bevorzugte_Domain_Nicht()
    {
        var tid = Guid.NewGuid();

        _resolver.RegisterMapping(tid, "contoso.onmicrosoft.com");
        _resolver.RegisterMapping(tid, "contoso.com");

        var identity = _resolver.Resolve(tid.ToString("D"));

        Assert.Equal(tid, identity.TenantId);
        Assert.Equal("contoso.onmicrosoft.com", identity.TenantDomain);
    }

    /// <summary>
    /// URI-Input wird korrekt in eine TenantDomain umgewandelt (Host-Teil).
    /// </summary>
    [Fact]
    public void Resolve_Uri_Input_Nutzt_Host_Als_TenantDomain()
    {
        var identity = _resolver.Resolve("https://contoso.com");

        Assert.Null(identity.TenantId);
        Assert.Equal("contoso.com", identity.TenantDomain);
        Assert.Equal("https://contoso.com", identity.Input);
    }
}