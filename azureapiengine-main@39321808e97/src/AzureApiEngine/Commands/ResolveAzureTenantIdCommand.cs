using System;
using System.Management.Automation;

namespace AzureApiEngine.Commands;

/// <summary>
/// Versucht, aus einer GUID, Domäne, URL oder einem Tenant-Namen
/// eine Azure AD TenantId (GUID) aufzulösen.
/// </summary>
/// <remarks>
/// Die Auflösung erfolgt in zwei Stufen:
/// <list type="number">
///   <item><description>
///     Wenn eine <see cref="AzureApiEngine"/> angegeben ist, wird zunächst
///     anhand des internen <see cref="TenantIdentityResolver"/> versucht,
///     die TenantId aus bereits bekannten Zuordnungen (GUIDs und Domänen)
///     zu ermitteln. Anschließend kann optional eine anonyme Discovery
///     über den OpenID-Endpoint erfolgen.
///   </description></item>
///   <item><description>
///     Wenn keine Engine übergeben wurde, wird direkt über den anonymen
///     OpenID-Discovery-Endpunkt
///     <c>https://login.microsoftonline.com/{identifier}/v2.0/.well-known/openid-configuration</c>
///     versucht, die TenantId zu bestimmen.
///   </description></item>
/// </list>
/// <para>
/// Dabei gilt:
/// </para>
/// <list type="bullet">
///   <item><description>
///     Ist der Input eine GUID, wird sie direkt als TenantId zurückgegeben.
///   </description></item>
///   <item><description>
///     Ist der Input eine URI (z. B. <c>https://contoso.com</c>), wird der Host-Teil als Tenant-Domäne genutzt.
///   </description></item>
///   <item><description>
///     Ist der Input weder GUID noch URI, wird er als Domäne oder Tenantname interpretiert.
///     Enthält er einen Punkt, wird er als Domäne verwendet; andernfalls wird
///     <c>.onmicrosoft.com</c> angehängt.
///   </description></item>
///   <item><description>
///     Kann aus dem <c>issuer</c>-Feld der Discovery-Antwort keine konkrete GUID extrahiert werden,
///     gibt das Cmdlet <c>$null</c> zurück.
///   </description></item>
/// </list>
/// </remarks>
/// <example>
///   <code>
///   PS&gt; Resolve-AzureTenantId "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
///   PS&gt; Resolve-AzureTenantId -Engine $engine "contoso.com"
///   PS&gt; Resolve-AzureTenantId "https://contoso.onmicrosoft.com"
///   PS&gt; Resolve-AzureTenantId "contoso"
///   </code>
/// </example>
[Cmdlet("Resolve", "AzureTenantId")]
[OutputType(typeof(string))]
public sealed class ResolveAzureTenantIdCommand : PSCmdlet
{
    /// <summary>
    /// Optional: Engine, deren interner TenantIdentityResolver zunächst verwendet wird,
    /// um bekannte Tenant-Mappings auszuwerten. Wenn nicht angegeben, wird direkt
    /// der anonyme Discovery-Endpunkt genutzt.
    /// </summary>
    [Parameter(Mandatory = false)]
    [ValidateNotNull]
    public AzureApiEngine? Engine { get; set; }

    /// <summary>
    /// TenantId (GUID), Domäne, URL oder Tenant-Name.
    /// Beispiele: <c>contoso</c>, <c>contoso.com</c>, <c>https://contoso.com</c>,
    /// <c>contoso.onmicrosoft.com</c>, <c>aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee</c>.
    /// </summary>
    [Parameter(Mandatory = true, Position = 0, ValueFromPipeline = true, ValueFromPipelineByPropertyName = true)]
    [ValidateNotNullOrEmpty]
    public string Tenant { get; set; } = null!;

    /// <summary>
    /// Timeout (in Sekunden) für die HTTP-Anfrage an den Discovery-Endpunkt.
    /// Standard: 15 Sekunden.
    /// </summary>
    [Parameter(HelpMessage = "Timeout der HTTP-Abfrage in Sekunden (default: 15)")]
    [ValidateRange(1, 120)]
    public int TimeoutSeconds { get; set; } = 15;

    /// <summary>
    /// Versucht zunächst, die TenantId über bereits bekannte Zuordnungen in der
    /// Engine (TenantIdentityResolver) zu bestimmen und nutzt, falls das nicht
    /// möglich ist oder keine Engine angegeben wurde, den anonymen
    /// OpenID-Discovery-Endpunkt als Fallback.
    /// </summary>
    protected override void ProcessRecord()
    {
        var input = Tenant.Trim();

        // 1) GUID → direkt zurückgeben (zentraler Helper)
        if (TenantInputNormalizer.TryParseGuid(input, out var guid))
        {
            WriteVerbose($"Resolve-AzureTenantId: input [{input}] recognized as GUID.");
            WriteObject(guid.ToString("D"), enumerateCollection: false);
            return;
        }

        // 2/3) Domäne aus Input ableiten (URI / Domain / Name)
        string tenantDomain;
        try
        {
            tenantDomain = TenantInputNormalizer.GetTenantDomain(input);
        }
        catch (ArgumentException ex)
        {
            ThrowTerminatingError(new ErrorRecord(
                ex,
                "InvalidTenantInput",
                ErrorCategory.InvalidArgument,
                input));
            return;
        }

        if (Uri.TryCreate(input, UriKind.Absolute, out _))
        {
            WriteVerbose($"Resolve-AzureTenantId: input [{input}] recognized as URI, using host [{tenantDomain}].");
        }
        else if (input.Contains('.', StringComparison.Ordinal))
        {
            WriteVerbose($"Resolve-AzureTenantId: input [{input}] recognized as domain.");
        }
        else
        {
            WriteVerbose($"Resolve-AzureTenantId: input [{input}] treated as domain label, using [{tenantDomain}].");
        }

        Guid? resolved;

        if (Engine is not null)
        {
            // 4) Engine-basiert: IdentityService nutzen (Cache + Discovery)
            WriteVerbose("Resolve-AzureTenantId: using engine identity service (cache + discovery).");

            var identityService = Engine.CreateIdentityService();
            resolved = identityService
                .TryResolveTenantIdAsync(
                    input,
                    useAnonymousDiscovery: true, // Cmdlet soll den Fallback immer nutzen
                    timeout: TimeSpan.FromSeconds(TimeoutSeconds),
                    ct: default)
                .GetAwaiter()
                .GetResult();

            if (resolved.HasValue)
            {
                WriteVerbose($"Resolve-AzureTenantId: identity service resolved [{input}] to [{resolved.Value:D}].");
            }
            else
            {
                WriteVerbose($"Resolve-AzureTenantId: identity service could not resolve a GUID for [{input}].");
            }
        }
        else
        {
            // 5) Kein Engine-Objekt: direkt Discovery-Helfer nutzen
            WriteVerbose("Resolve-AzureTenantId: no engine provided, using anonymous discovery only.");

            var timeout = TimeSpan.FromSeconds(TimeoutSeconds);
            using var cts = new System.Threading.CancellationTokenSource(timeout);

            resolved = TenantDiscoveryHelper
                .TryResolveTenantIdFromDomainAsync(tenantDomain, timeout, cts.Token)
                .GetAwaiter()
                .GetResult();

            if (resolved.HasValue)
            {
                WriteVerbose($"Resolve-AzureTenantId: anonymous discovery resolved [{tenantDomain}] to [{resolved.Value:D}].");
            }
            else
            {
                WriteVerbose($"Resolve-AzureTenantId: no concrete GUID could be resolved for domain [{tenantDomain}].");
            }
        }

        if (resolved.HasValue)
        {
            WriteObject(resolved.Value.ToString("D"), enumerateCollection: false);
        }
        // Kein Ergebnis → keine Ausgabe ($null)
    }
}