using System;

namespace AzureApiEngine;

/// <summary>
/// Beschreibt die Konfiguration für den Zugriff auf die Storage Table,
/// die Service-Principal-Informationen für Tenants enthält.
/// </summary>
public sealed class StorageTableConfig
{
    /// <summary>
    /// TenantId (GUID) des Tenants, in dem die Storage-Account-Konfiguration liegt.
    /// </summary>
    public Guid ConfigTenantId { get; set; }

    /// <summary>
    /// ClientId (GUID) der App-Registrierung, die für den Zugriff auf die Storage Table
    /// verwendet werden soll.
    /// </summary>
    public Guid ClientId { get; set; }

    /// <summary>
    /// Thumbprint des Zertifikats, das für die Client-Authentifizierung verwendet wird.
    /// </summary>
    public string CertThumb { get; set; } = string.Empty;

    /// <summary>
    /// Name des Storage-Accounts, der die Tabelle mit der Tenant-Konfiguration enthält.
    /// </summary>
    public string StorageAccountName { get; set; } = string.Empty;

    /// <summary>
    /// Name der Storage Table, die die Tenant-Konfiguration enthält.
    /// </summary>
    public string TableName { get; set; } = string.Empty;

    /// <summary>
    /// Validiert die Konfiguration und wirft bei ungültigen Werten eine
    /// <see cref="ArgumentOutOfRangeException"/> oder <see cref="ArgumentException"/>.
    /// </summary>
    public void Validate()
    {
        if (ConfigTenantId == Guid.Empty)
            throw new ArgumentException("ConfigTenantId must be a non-empty GUID.", nameof(ConfigTenantId));
        if (ClientId == Guid.Empty)
            throw new ArgumentException("ClientId must be a non-empty GUID.", nameof(ClientId));
        if (string.IsNullOrWhiteSpace(CertThumb))
            throw new ArgumentException("CertThumb must not be null or empty.", nameof(CertThumb));
        if (string.IsNullOrWhiteSpace(StorageAccountName))
            throw new ArgumentException("StorageAccountName must not be null or empty.", nameof(StorageAccountName));
        if (string.IsNullOrWhiteSpace(TableName))
            throw new ArgumentException("TableName must not be null or empty.", nameof(TableName));
    }
}