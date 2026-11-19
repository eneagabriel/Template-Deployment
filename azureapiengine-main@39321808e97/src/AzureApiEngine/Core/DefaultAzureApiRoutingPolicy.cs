using System;

namespace AzureApiEngine;

/// <summary>
/// Standard-Routing-Policy für AzureApiEngine:
/// - Microsoft Graph: https://graph.microsoft.com/...
/// - Azure Resource Manager: https://management.azure.com/...
/// - Azure Key Vault: https://{vault}.vault.azure.net/...
/// - Azure Storage Tables: https://{account}.table.core.windows.net/...
/// </summary>
public sealed class DefaultAzureApiRoutingPolicy : IAzureApiRoutingPolicy
{
    private const string GraphBase        = "https://graph.microsoft.com/";
    private const string ArmHost          = "management.azure.com";
    private const string KeyVaultHostSuf  = ".vault.azure.net";
    private const string StorageTableSuf  = ".table.core.windows.net";

    private const string GraphScope       = "https://graph.microsoft.com/.default";
    private const string ArmScope         = "https://management.azure.com/.default";
    private const string KeyVaultScope    = "https://vault.azure.net/.default";
    private const string StorageScope     = "https://storage.azure.com/.default";

    /// <summary>
    /// Liefert Routing-Informationen (Typ, Scope, Version, Flags) für eine URL.
    /// </summary>
    public RouteInfo Route(string url)
    {
        if (string.IsNullOrWhiteSpace(url))
            throw new ArgumentException("URL must not be null or empty.", nameof(url));

        var uri = new Uri(url);

        var isGraph   = url.StartsWith(GraphBase, StringComparison.OrdinalIgnoreCase);
        var isArm     = uri.Host.Contains(ArmHost, StringComparison.OrdinalIgnoreCase);
        var isKv      = uri.Host.EndsWith(KeyVaultHostSuf, StringComparison.OrdinalIgnoreCase);
        var isStorage = uri.Host.EndsWith(StorageTableSuf, StringComparison.OrdinalIgnoreCase);

        string          apiType;
        string          scope;
        string?         graphVersion = null;
        PagingKind      pagingKind;
        ApiResourceScope scopeKind;

        if (isArm)
        {
            apiType    = "Arm";
            scope      = ArmScope;
            pagingKind = PagingKind.ArmNextLink;
            scopeKind  = ApiResourceScope.Arm;
        }
        else if (isKv)
        {
            apiType    = "KeyVault";
            scope      = KeyVaultScope;
            pagingKind = PagingKind.KeyVaultNextLink;
            scopeKind  = ApiResourceScope.KeyVault;
        }
        else if (isStorage)
        {
            apiType    = "Storage";
            scope      = StorageScope;
            pagingKind = PagingKind.StorageContinuation;
            scopeKind  = ApiResourceScope.Storage;
        }
        else
        {
            apiType      = "Graph";
            scope        = GraphScope;
            graphVersion = GetGraphVersion(url);
            pagingKind   = PagingKind.GraphOData;
            scopeKind    = ApiResourceScope.Graph;
        }

        return new RouteInfo(
            apiType,
            scope,
            graphVersion,
            isGraph,
            isArm,
            pagingKind,
            scopeKind);
    }

    /// <summary>
    /// Bestimmt die Graph-Version (v1.0 oder beta) aus der URL.
    /// </summary>
    private static string GetGraphVersion(string url)
        => url.Contains("/beta/", StringComparison.OrdinalIgnoreCase)
            ? "beta"
            : "v1.0";
}