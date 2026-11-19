namespace AzureApiEngine;

/// <summary>
/// Paging-Typ für eine API-Route.
/// </summary>
public enum PagingKind
{
    /// <summary>Kein automatisches Paging.</summary>
    None = 0,

    /// <summary>Microsoft Graph: @odata.nextLink im Body.</summary>
    GraphOData = 1,

    /// <summary>Azure Resource Manager: nextLink im Body.</summary>
    ArmNextLink = 2,

    /// <summary>Azure Key Vault: nextLink im Body.</summary>
    KeyVaultNextLink = 3,

    /// <summary>Azure Storage Tables: Continuation-Header (x-ms-continuation-NextPartitionKey/NextRowKey).</summary>
    StorageContinuation = 4
}