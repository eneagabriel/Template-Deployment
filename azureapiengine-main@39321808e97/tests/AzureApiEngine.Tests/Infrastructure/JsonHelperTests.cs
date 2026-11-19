using System.Management.Automation;
using AzureApiEngine;
using Xunit;

namespace AzureApiEngine.Tests;

/// <summary>
/// Tests für JsonHelper (JSON → PowerShell-kompatible Typen).
/// </summary>
public class JsonHelperTests
{
    [Fact]
    public void FromJson_Parses_Object_To_PSObject()
    {
        const string json = @"{
          ""name"": ""Alice"",
          ""age"": 42,
          ""active"": true
        }";

        var result = JsonHelper.FromJson(json);

        var pso = Assert.IsType<PSObject>(result);

        Assert.Equal("Alice", pso.Properties["name"].Value);
        Assert.Equal(42L, pso.Properties["age"].Value);
        Assert.Equal(true, pso.Properties["active"].Value);
    }

    [Fact]
    public void FromJson_Parses_Array_To_ObjectArray()
    {
        const string json = @"[ 1, ""two"", false ]";

        var result = JsonHelper.FromJson(json);

        var arr = Assert.IsType<object[]>(result);
        Assert.Equal(3, arr.Length);
        Assert.Equal(1L, arr[0]);
        Assert.Equal("two", arr[1]);
        Assert.Equal(false, arr[2]);
    }

    [Fact]
    public void FromJson_Parses_Primitives()
    {
        Assert.Equal("hello", JsonHelper.FromJson(@"""hello"""));
        Assert.Equal(123L, JsonHelper.FromJson("123"));
        Assert.Equal(3.14d, JsonHelper.FromJson("3.14"));
        Assert.Equal(true, JsonHelper.FromJson("true"));
        Assert.Equal(false, JsonHelper.FromJson("false"));
    }

    [Fact]
    public void FromJson_InvalidJson_Returns_OriginalString()
    {
        const string invalid = @"{ not valid json";

        var result = JsonHelper.FromJson(invalid);

        Assert.Equal(invalid, result);
    }
}