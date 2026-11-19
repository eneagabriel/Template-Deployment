namespace AzureApiEngine;

/// <summary>
/// Beschreibt, für welche API-Ressource/Scope eine Confidential-Client-App
/// im <see cref="MultiTenantMsalProvider"/> verwendet werden soll.
/// </summary>
public enum ApiResourceScope
{
    /// <summary>
    /// Default-App für alle Scopes, für die kein spezieller Scope-Typ registriert wurde.
    /// </summary>
    Default = 0,

    /// <summary>
    /// App für Microsoft Graph (https://graph.microsoft.com/.default).
    /// </summary>
    Graph = 1,

    /// <summary>
    /// App für Azure Resource Manager (https://management.azure.com/.default).
    /// </summary>
    Arm = 2,

    /// <summary>
    /// App für Azure Key Vault (https://vault.azure.net/.default).
    /// </summary>
    KeyVault = 3,

    /// <summary>
    /// App für Azure Storage (https://storage.azure.com/.default).
    /// </summary>
    Storage = 4
}