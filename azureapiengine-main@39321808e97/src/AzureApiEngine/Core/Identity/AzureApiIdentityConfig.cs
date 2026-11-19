using System;
using System.Collections.Generic;
using System.Text.Json.Serialization;

namespace AzureApiEngine;

/// <summary>
/// JSON-basiertes Konfigurationsmodell für die Identity-Schicht der AzureApiEngine.
/// Dient als hochaggregierte Source-of-Truth für:
/// - Service-Principal-Registrierung pro Tenant (optional),
/// - Konfiguration einer Storage Table für zusätzliche ServicePrincipals,
/// - globale Default-ServicePrincipal-Overrides.
/// </summary>
public sealed class AzureApiIdentityConfig
{
    /// <summary>
    /// Optional: StorageTableConfig für einen ServicePrincipal-Katalog.
    /// Wenn gesetzt, wird beim Erzeugen der Engine ein ServicePrincipalCatalog geladen.
    /// </summary>
    [JsonPropertyName("storageTable")]
    public StorageTableConfig? StorageTable { get; set; }

    /// <summary>
    /// Optionaler globaler Default-ServicePrincipal-DisplayName,
    /// der für Requests ohne explizite Overrides verwendet wird.
    /// Exklusiv zu DefaultServicePrincipalClientId.
    /// </summary>
    [JsonPropertyName("defaultServicePrincipalName")]
    public string? DefaultServicePrincipalName { get; set; }

    /// <summary>
    /// Optionale globale Default-ServicePrincipal-ClientId (AppId),
    /// die für Requests ohne explizite Overrides verwendet wird.
    /// Exklusiv zu DefaultServicePrincipalName.
    /// </summary>
    [JsonPropertyName("defaultServicePrincipalClientId")]
    public Guid? DefaultServicePrincipalClientId { get; set; }

    /// <summary>
    /// Steuert, ob als letzter Fallback eine anonyme Tenant-Discovery über
    /// den öffentlichen OpenID-Endpoint durchgeführt wird, wenn ein Tenant
    /// noch nicht bekannt ist.
    /// </summary>
    [JsonPropertyName("enableTenantDiscoveryFallback")]
    public bool EnableTenantDiscoveryFallback { get; set; } = false;

    /// <summary>
    /// Optionale explizite Tenant-Registrierungen (Confidential-Clients)
    /// pro TenantId und ScopeKind. Diese sind nur nötig, wenn kein Storage-Table
    /// genutzt wird oder wenn zusätzliche Client-Registrierungen erforderlich sind.
    /// </summary>
    [JsonPropertyName("tenantRegistrations")]
    public List<IdentityTenantRegistration> TenantRegistrations { get; set; } = new();
}

/// <summary>
/// Beschreibt eine direkte Tenant-Registrierung für die AzureApiEngine.
/// Kann unabhängig vom ServicePrincipalCatalog genutzt werden, um
/// zusätzliche Confidential-Clients zu registrieren.
/// </summary>
public sealed class IdentityTenantRegistration
{
    /// <summary>
    /// TenantId (GUID oder Domäne), für die diese Registrierung gilt.
    /// </summary>
    [JsonPropertyName("tenantId")]
    public string TenantId { get; set; } = string.Empty;

    /// <summary>
    /// ClientId (AppId) der App-Registrierung.
    /// </summary>
    [JsonPropertyName("clientId")]
    public string ClientId { get; set; } = string.Empty;

    /// <summary>
    /// "Secret" oder "Certificate".
    /// </summary>
    [JsonPropertyName("credentialType")]
    public string CredentialType { get; set; } = "Secret";

    /// <summary>
    /// Secret oder Zertifikats-Thumbprint im CurrentUser\My-Store,
    /// abhängig von CredentialType.
    /// </summary>
    [JsonPropertyName("credential")]
    public string Credential { get; set; } = string.Empty;

    /// <summary>
    /// Optionale ApiResourceScope-Zuordnung:
    /// "Default", "Graph", "Arm", "KeyVault", "Storage".
    /// Default: "Default".
    /// </summary>
    [JsonPropertyName("apiResourceScope")]
    public string ApiResourceScope { get; set; } = "Default";
}