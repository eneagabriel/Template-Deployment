namespace AzureApiEngine;

/// <summary>
/// Ergebnis der Routing-Entscheidung für eine URL.
/// </summary>
/// <param name="ApiType">API-Typ, z. B. "Graph" oder "Arm".</param>
/// <param name="Scope">Scope/Resource, z. B. https://graph.microsoft.com/.default.</param>
/// <param name="GraphVersion">Graph-Version (z. B. "v1.0" oder "beta"), bei Nicht-Graph-URLs null.</param>
/// <param name="IsGraph">Gibt an, ob die URL eine Microsoft Graph-URL ist.</param>
/// <param name="IsArm">Gibt an, ob die URL eine ARM-URL ist.</param>
/// <param name="PagingKind">Paging-Typ für diese API (z. B. GraphOData, ArmNextLink, KeyVaultNextLink, StorageContinuation, None).</param>
/// <param name="ScopeKind">
/// Logischer Scope-Typ (Default, Graph, Arm, KeyVault, Storage),
/// der z.B. zur Auswahl der passenden App-Registrierung im
/// <see cref="MultiTenantMsalProvider"/> verwendet werden kann.
/// </param>
public sealed record RouteInfo(
    string           ApiType,
    string           Scope,
    string?          GraphVersion,
    bool             IsGraph,
    bool             IsArm,
    PagingKind       PagingKind = PagingKind.None,
    ApiResourceScope ScopeKind  = ApiResourceScope.Default);

/// <summary>
/// Kapselt die Zuordnung von URLs zu API-Typen (Graph/Arm), Scopes und Graph-Versionen.
/// </summary>
public interface IAzureApiRoutingPolicy
{
    /// <summary>
    /// Liefert alle relevanten Routing-Informationen für eine URL.
    /// </summary>
    /// <param name="url">Ziel-URL des Requests.</param>
    RouteInfo Route(string url);
}