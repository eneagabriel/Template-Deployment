using System;
using System.Management.Automation;
using System.Threading;
using AzureApiEngine.Logging;

namespace AzureApiEngine.Commands;

/// <summary>
/// Stellt eine interaktive Benutzerverbindung zur AzureApiEngine her
/// (ähnlich <c>Connect-MgGraph</c>) und hinterlegt das resultierende
/// Access-Token im internen Token-Store der Engine.
/// </summary>
/// <remarks>
/// <para>
/// Es wird ein MSAL Public Client verwendet, um für den angegebenen Tenant
/// (oder eine generische Authority wie <c>organizations</c>) und die gewünschten
/// Scopes ein Benutzer-Token interaktiv (Browser/Systembrowser) zu erwerben.
/// </para>
/// <para>
/// Standardmäßig wird die Public-Client-Id des Microsoft Graph PowerShell SDK
/// verwendet (<c>14d82eec-204b-4c2f-b7e8-296a70dab67e</c>), sodass sich das
/// Verhalten an <c>Connect-MgGraph</c> anlehnt. Optional kann eine eigene
/// ClientId angegeben werden.
/// </para>
/// <para>
/// Die tatsächlich verwendete AuthorityTenant wird aus der normalisierten
/// Tenant-Identität abgeleitet (GUID oder Domain), die effektive TenantId (GUID)
/// aus dem MSAL-Result übernommen und für die Zuordnung im
/// <see cref="TokenIsolationStore"/> verwendet.
/// Zusätzlich werden Tenant-GUID und bekannte Domänen im
/// <see cref="TenantIdentityResolver"/> der Engine registriert, sodass spätere
/// Requests mit unterschiedlichen, aber gültigen Bezeichnern konsistent
/// auf denselben Tenant gemappt werden können.
/// </para>
/// <para>
/// Das Cmdlet gibt ein <see cref="AzureApiTenantRegistrationInfo"/>-Objekt zurück,
/// das u. a. AuthorityTenant, EffectiveTenant, ClientId, Scopes und ExpiresAt enthält.
/// </para>
/// </remarks>
[Cmdlet(VerbsCommunications.Connect, "AzureApiEngine")]
[OutputType(typeof(AzureApiTenantRegistrationInfo))]
public sealed class ConnectAzureApiEngineCommand : PSCmdlet
{
    private readonly CancellationTokenSource _cts = new();

    /// <summary>
    /// Default-ClientId, die auch vom Microsoft Graph PowerShell SDK
    /// (Connect-MgGraph) verwendet wird.
    /// </summary>
    private const string DefaultPublicClientId = "14d82eec-204b-4c2f-b7e8-296a70dab67e";

    /// <summary>
    /// Engine, für die ein interaktiver Benutzer-Login eingerichtet werden soll.
    /// </summary>
    [Parameter(Mandatory = true, ValueFromPipeline = true)]
    [ValidateNotNull]
    public AzureApiEngine Engine { get; set; } = null!;

    /// <summary>
    /// Optional: TenantId (GUID, Domain oder Tenantname), für die interaktiv angemeldet werden soll.
    /// Wenn nicht angegeben, wird "organizations" als Authority verwendet, sodass
    /// der Benutzer den Tenant im Login-Dialog auswählt.
    /// </summary>
    [Parameter(Mandatory = false)]
    [ValidateNotNullOrEmpty]
    public string? TenantId { get; set; }

    /// <summary>
    /// Optional: ClientId der Public-Client-App-Registrierung.
    /// Wenn nicht angegeben, wird die Standard-ClientId des Microsoft Graph
    /// PowerShell SDK verwendet.
    /// </summary>
    [Parameter(Mandatory = false)]
    [ValidateNotNullOrEmpty]
    public string? ClientId { get; set; }

    /// <summary>
    /// Scopes wie bei <c>Connect-MgGraph -Scopes</c>, z. B. "User.Read.All" oder "Directory.Read.All".
    /// Wenn keine Scopes angegeben werden, wird standardmäßig
    /// <c>https://graph.microsoft.com/.default</c> verwendet.
    /// </summary>
    [Parameter]
    public string[] Scopes { get; set; } = Array.Empty<string>();

    /// <summary>
    /// Optionale RedirectUri für den interaktiven Flow.
    /// Wenn nicht angegeben, werden die MSAL-Defaults genutzt.
    /// </summary>
    [Parameter]
    public string? RedirectUri { get; set; }

    /// <summary>
    /// Optionaler Benutzername für die interaktive Anmeldung. Der LoginHint
    /// wird sowohl bei der Kontenwahl im MSAL-Cache als auch im Browserdialog verwendet.
    /// </summary>
    [Parameter]
    [ValidateNotNullOrEmpty]
    public string? LoginHint { get; set; }

    /// <summary>
    /// Erzwingt eine sichtbare MSAL-Kontoauswahl statt der stillen Verwendung des ersten
    /// für den Tenant gecachten Kontos. Geeignet für den ersten Login eines neuen Member-Tenants.
    /// </summary>
    [Parameter]
    public SwitchParameter ForceAccountSelection { get; set; }

    /// <summary>
    /// Wird aufgerufen, wenn die Pipeline/der Nutzer das Cmdlet abbricht.
    /// </summary>
    protected override void StopProcessing()
        => _cts.Cancel();

    /// <summary>
    /// Führt den interaktiven Login durch, hinterlegt das Token im TokenStore,
    /// aktualisiert das Tenant-Mapping und gibt Informationen zum Login als
    /// <see cref="AzureApiTenantRegistrationInfo"/> zurück.
    /// </summary>
    protected override void ProcessRecord()
    {
        if (Engine.Msal is not IMultiTenantMsalProvider provider)
            throw new InvalidOperationException("Engine.Msal must implement IMultiTenantMsalProvider for interactive login.");

        var scopes = (Scopes is null || Scopes.Length == 0)
            ? new[] { "https://graph.microsoft.com/.default" }
            : Scopes;

        var clientIdToUse = string.IsNullOrWhiteSpace(ClientId)
            ? DefaultPublicClientId
            : ClientId;

        string authorityTenantKey;
        TenantIdentity? identity = null;

        if (string.IsNullOrWhiteSpace(TenantId))
        {
            // Kein spezifischer Tenant → organizations
            authorityTenantKey = "organizations";
        }
        else
        {
            // TenantInput normalisieren (GUID/Domain/Name) und
            // als AuthorityTenantKey GUID (wenn bekannt) oder Domäne verwenden.
            identity = Engine.TenantResolver.Resolve(TenantId);
            authorityTenantKey = identity.TenantId.HasValue
                ? identity.TenantId.Value.ToString("D")
                : identity.TenantDomain ?? identity.Input;
        }

        WriteVerbose($"AzureApiEngine: Interactive login for AuthorityTenant=[{authorityTenantKey}], Scopes=[{string.Join(" ", scopes)}], ClientId=[{clientIdToUse}].");

        var tokenEntry = provider
            .AcquireInteractiveAsync(
                authorityTenantKey,
                scopes,
                clientIdToUse!,
                RedirectUri,
                LoginHint,
                ForceAccountSelection.IsPresent,
                _cts.Token)
            .GetAwaiter()
            .GetResult();

        var effectiveTenantId = !string.IsNullOrWhiteSpace(tokenEntry.TenantId)
            ? tokenEntry.TenantId!
            : authorityTenantKey;

        WriteVerbose($"AzureApiEngine: Effective TenantId for login is [{effectiveTenantId}].");

        // Tenant-GUID aus dem Token extrahieren und Mapping aktualisieren
        if (Guid.TryParse(tokenEntry.TenantId, out var effGuid))
        {
            var resolver = Engine.TenantResolver;

            // Prüfen, ob bereits eine bevorzugte Domain-Zuordnung existiert.
            var hasMapping = resolver.HasDomainMapping(effGuid);

            if (!hasMapping && identity is not null && !string.IsNullOrWhiteSpace(identity.TenantDomain))
            {
                resolver.RegisterMapping(effGuid, identity.TenantDomain);
                hasMapping = true;
            }

            if (!hasMapping && !string.IsNullOrWhiteSpace(TenantId) &&
                TenantId.Contains('.', StringComparison.Ordinal))
            {
                resolver.RegisterMapping(effGuid, TenantId);
                hasMapping = true;
            }

            if (!hasMapping &&
                !string.IsNullOrWhiteSpace(tokenEntry.UserPrincipalName) &&
                tokenEntry.UserPrincipalName.Contains('@', StringComparison.Ordinal))
            {
                var domain = tokenEntry.UserPrincipalName[(tokenEntry.UserPrincipalName.IndexOf('@') + 1)..].Trim();
                if (!string.IsNullOrWhiteSpace(domain))
                {
                    resolver.RegisterMapping(effGuid, domain);
                }
            }

            if (!hasMapping && identity is null && string.Equals(authorityTenantKey, "organizations", StringComparison.OrdinalIgnoreCase))
            {
                Engine.Observer?.Warn(
                    AzureApiLogEventKind.Identity,
                    "Interactive login via 'organizations' succeeded, but no tenant domain mapping could be established.",
                    subSource: "ConnectAzureApiEngine",
                    tenantId: effGuid.ToString("D"));
            }
        }

        // Token im TokenStore für alle angeforderten Scopes hinterlegen
        foreach (var scope in scopes)
        {
            Engine.SetTokenForTenantAndScope(effectiveTenantId, scope, tokenEntry);
        }

        WriteVerbose($"AzureApiEngine: Interactive login successful, token expires at {tokenEntry.ExpiresAt:O}.");

        Engine.Observer?.Info(
            AzureApiLogEventKind.Identity,
            $"Interactive login completed (AuthorityTenant={authorityTenantKey}, EffectiveTenant={effectiveTenantId}).",
            tenantId: tokenEntry.TenantId,
            subSource: "ConnectAzureApiEngine");

        var info = new AzureApiTenantRegistrationInfo
        {
            AuthorityTenant       = authorityTenantKey,
            EffectiveTenant       = effectiveTenantId,
            Account               = tokenEntry.UserPrincipalName ?? string.Empty,
            ClientId              = clientIdToUse!,
            AuthKind              = "Interactive",
            CertificateThumbprint = null,
            ApiResourceScope      = "Graph",
            Scopes                = scopes,
            ExpiresAt             = tokenEntry.ExpiresAt,
            RegisteredAt          = DateTimeOffset.UtcNow
        };

        WriteObject(info);
    }

    /// <summary>
    /// Wird am Ende der Pipeline aufgerufen; gibt den internen CTS frei.
    /// </summary>
    protected override void EndProcessing()
        => _cts.Dispose();
}