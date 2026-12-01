#Requires -Version 7.6

<#
.SYNOPSIS
    Evaluates the AzureApiEngine as sign-in and transport layer for the governance handshake.

.DESCRIPTION
    Spike for the decision "evaluate the module before building Phase 2" (daily of 18 November). It combines the
    two reviewed sources:

      AzureApiEngine             Connect-AzureApiEngine signs in once per tenant and keeps one access token per
                                 tenant in the same process (no second terminal). Invoke-AzureApiRequest and
                                 Add-AzureApiRequest are the transport (retry, paging, error summary).
      Set-EntraDomainFederation  Orchestration pattern: engine life cycle in try/finally, one isolated try/catch
                                 per tenant, a result list with a fixed vocabulary, a summary and -WhatIf
                                 pass-through.

    For the governing tenant and every governed tenant the script collects the data the open questions of the
    daily depend on:

      connect            Interactive sign-in with the default scope (https://graph.microsoft.com/.default).
      token-claims       Account, client and tenant of the token.
      consent-scopes     Whether the pre-provisioned consent delivers every required delegated scope.
      mfa-claim          amr and acrs of the sign-in token (is a second MFA prompt needed for the activation?).
      pim-state          Whether -ActivationRole is active, eligible or missing.
      role-in-token      Whether the claim wids already contains the role.
      governance-api     Read-only probe of the Tenant Governance API (HTTP 200, or 403 without the role).
      activation-gate    Whether every tenant passed preflight before any PIM write is allowed.
      activation         (-Activate, after the global gate) selfActivate with the sign-in token, then checks again:
                         the token the engine still holds, then, if the role is missing in it, a second
                         interactive sign-in.
      parallel-requests  One request per tenant in flight at the same time; every answer must belong to its tenant.

    The script sends no invitation and changes nothing except the optional PIM activation (-Activate; -WhatIf
    skips it). Tokens are decoded in memory only and are never printed or stored.

.PARAMETER GoverningTenantFqdn
    Mandatory. FQDN or tenant GUID of the governing tenant.

.PARAMETER GovernedTenantFqdn
    Mandatory. One or more governed tenants (FQDN or tenant GUID).

.PARAMETER ActivationRole
    The Entra role that is checked and, with -Activate, activated in every tenant. No fallback: the operator
    chooses the role (Acesa holds only Tenant Governance Administrator).

.PARAMETER Activate
    Activates -ActivationRole through PIM where it is only eligible, and renews the token where it lacks the
    role. All configured tenants must pass consent, role, MFA and governance preflight before the first PIM write.
    Without the switch the run is read-only. -WhatIf shows the activation without sending it.

.PARAMETER RoleActivationDurationMinutes
    Activation duration (default 60). The PIM policy of the tenant must allow it.

.PARAMETER RoleActivationJustification
    Justification of the activation (mandatory in many PIM policies).

.PARAMETER EngineModulePath
    Path to AzureApiEngine.psd1 or the module name (default AzureApiEngine).

.PARAMETER ClientId
    Optional public client. Default is the client of the Microsoft Graph PowerShell SDK, so the consent that
    exists for it applies.

.PARAMETER Diagnostic
    Writes the log of the engine (token acquisition, retries, circuit breaker) to the console.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'master001.onmicrosoft.com'
        GovernedTenantFqdn  = 'member001.onmicrosoft.com'
        ActivationRole      = 'Tenant Governance Administrator'
    }
    .\governanceRelationships\Test-GovernanceEngineFit.ps1 @params

    Read-only run: the operator chooses the account for each tenant; claims, consent, tenant identity, PIM state
    and the Tenant Governance probe are checked before dependent requests continue.

.EXAMPLE
    .\governanceRelationships\Test-GovernanceEngineFit.ps1 @params -Activate -WhatIf

    Shows which role would be activated in which tenant, without activating it.

.EXAMPLE
    .\governanceRelationships\Test-GovernanceEngineFit.ps1 @params -Activate

    Activates the role where it is eligible, compares the token before and after, and renews it by a second
    interactive sign-in where needed.

.NOTES
    Prerequisites:
      - PowerShell 7.6 or newer: the engine is built for net10.0.
      - The module folder must contain AzureApiEngine.dll, Microsoft.Identity.Client.dll and
        Microsoft.IdentityModel.Abstractions.dll. A downloaded folder needs Unblock-File on RemoteSigned.
      - Consent for the required delegated scopes exists in every tenant (pre-provisioned by Atruvia). The engine
        asks for https://graph.microsoft.com/.default, so the token carries exactly what is consented.
      - The operator holds -ActivationRole in every tenant, at least eligible.

    How the claims are read: Connect-AzureApiEngine does not return the token. The script calls
    $Engine.Msal.AcquireInteractiveAsync with the same tenant, client and redirect URI; the engine then answers
    from its cache without a prompt. The second sign-in uses another redirect-URI string, which selects a new
    MSAL client with an empty cache, so MSAL cannot hand back the token issued before the activation. A
    -ForceRefresh parameter on Connect-AzureApiEngine would make this workaround unnecessary.

    The earlier live fit run used explicit login hints while validating the then-current engine integration. The
    runbook intentionally does not pass login hints now: the operator chooses the account, and the script verifies
    the resulting token and required scopes before any Graph operation.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GoverningTenantFqdn,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string[]] $GovernedTenantFqdn,

    [Parameter()]
    [ValidateSet('Tenant Governance Administrator', 'Global Administrator')]
    [string] $ActivationRole = 'Tenant Governance Administrator',

    [Parameter()]
    [switch] $Activate,

    [Parameter()]
    [ValidateRange(15, 1440)]
    [int] $RoleActivationDurationMinutes = 60,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'AzureApiEngine evaluation (Test-GovernanceEngineFit.ps1)',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = 'AzureApiEngine',

    [Parameter()]
    [string] $ClientId = '',

    [Parameter()]
    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

#region constants

$script:GraphV1 = 'https://graph.microsoft.com/v1.0'
$script:GraphDefaultScope = 'https://graph.microsoft.com/.default'
$script:GraphCliClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
$script:LoopbackRedirectUri = 'http://localhost'
$script:GuidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'

$script:RoleTemplateIds = @{
    'Tenant Governance Administrator' = '1981f584-96e9-4a6f-95b0-f522373f8fae'
    'Global Administrator'            = '62e90394-69f5-4237-9190-012177145e10'
}

# Same scope lists as Invoke-GovernanceHandshake.ps1.
$script:PimScopes = @(
    'RoleEligibilitySchedule.Read.Directory'
    'RoleAssignmentSchedule.ReadWrite.Directory'
    'User.Read'
)
$script:RequiredScopes = @{
    governing = @(
        'TenantGovernance-Setting.Read.All'
        'TenantGovernance-Invitation.Read.All'
        'TenantGovernance-Relationship.Read.All'
        'TenantGovernance-Request.ReadWrite.All'
        'TenantGovernance-PolicyTemplate.Read.All'
    ) + $script:PimScopes
    governed  = @(
        'TenantGovernance-Invitation.ReadWrite.All'
        'TenantGovernance-Request.ReadWrite.All'
    ) + $script:PimScopes
}

$script:CheckResults = [System.Collections.Generic.List[object]]::new()
$script:InteractiveSignIns = 0

#endregion constants

#region result functions

function Add-CheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Tenant,
        [Parameter(Mandatory)][string] $Check,
        [Parameter(Mandatory)]
        [ValidateSet('pass', 'fail', 'warn', 'info', 'skipped')]
        [string] $Status,
        [Parameter()][string] $Detail = ''
    )

    $script:CheckResults.Add([pscustomobject]@{
        Tenant = $Tenant
        Check  = $Check
        Status = $Status
        Detail = $Detail
    }) > $null

    $line = '|- {0,-22} {1,-7} {2}' -f $Check, $Status, $Detail

    if ($Status -eq 'fail') {
        Write-Warning $line
    }
    else {
        Write-Information $line
    }
}

function Get-CheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Check
    )

    return @($script:CheckResults | Where-Object { $_.Check -eq $Check })
}

function Write-CheckSummary {
    [CmdletBinding()]
    param()

    Write-Information ''
    Write-Information 'Check results:'

    foreach ($tenantGroup in ($script:CheckResults | Group-Object -Property Tenant)) {
        $counts = $tenantGroup.Group |
            Group-Object -Property Status |
            Sort-Object Name |
            ForEach-Object { '{0}={1}' -f $_.Name, $_.Count }
        Write-Information ('{0}: {1}' -f $tenantGroup.Name, ($counts -join ', '))
    }

    $overall = $script:CheckResults |
        Group-Object -Property Status |
        Sort-Object Name |
        ForEach-Object { '{0}={1}' -f $_.Name, $_.Count }

    Write-Information ('Summary: {0}' -f ($overall -join ', '))
}

function Write-EvaluationAnswer {
    [CmdletBinding()]
    param()

    $questions = [ordered]@{
        'tenant-check'      = 'Did the selected account sign in to the expected tenant?'
        'parallel-requests' = 'Two tokens at the same time in one process?'
        'consent-scopes'    = 'Is the pre-provisioned consent sufficient (default scope)?'
        'mfa-claim'         = 'MFA claim in the sign-in token?'
        'activation-gate'   = 'Did every tenant pass before activation was allowed?'
        'activation'        = 'Activation accepted with the sign-in token, without a second prompt?'
        'token-silent'      = 'Role in the token the engine still holds after the activation?'
        'token-fresh'       = 'Role in the token after a second interactive sign-in?'
    }

    Write-Information ''
    Write-Information 'Answers to the open questions:'

    foreach ($question in $questions.GetEnumerator()) {
        Write-Information $question.Value
        $rows = @(Get-CheckResult -Check $question.Key)

        if ($rows.Count -eq 0) {
            Write-Information '  not measured'
            continue
        }

        foreach ($row in $rows) {
            Write-Information ('  {0}: {1} - {2}' -f $row.Tenant, $row.Status, $row.Detail)
        }
    }

    Write-Information ('Interactive sign-ins used in this run: {0}' -f $script:InteractiveSignIns)
}

#endregion result functions

#region helpers: values and tokens

function Get-Prop {
    [CmdletBinding()]
    param(
        [Parameter()][AllowNull()][object] $InputObject,
        [Parameter(Mandatory)][string] $Name
    )

    if ($null -eq $InputObject) {
        return
    }

    $property = $InputObject.PSObject.Properties[$Name]

    if ($null -ne $property -and $null -ne $property.Value) {
        $property.Value
    }
}

function ConvertTo-UtcDateTime {
    [CmdletBinding()]
    param(
        [Parameter()][AllowNull()][object] $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
        return $null
    }

    if ($Value -is [datetime]) {
        return $Value.ToUniversalTime()
    }

    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal

    if ([datetimeoffset]::TryParse([string] $Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }

    return $null
}

function ConvertFrom-AccessToken {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $AccessToken
    )

    $segments = $AccessToken.Split('.')

    if ($segments.Count -lt 2) {
        throw 'The access token has no decodable payload segment.'
    }

    $payloadText = $segments[1].Replace('-', '+').Replace('_', '/')
    $payloadText = $payloadText.PadRight($payloadText.Length + (4 - $payloadText.Length % 4) % 4, '=')
    $payload = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payloadText)) |
        ConvertFrom-Json -ErrorAction Stop

    $issuedAt = [datetimeoffset]::FromUnixTimeSeconds([long] (Get-Prop $payload 'iat')).UtcDateTime
    $expires = [datetimeoffset]::FromUnixTimeSeconds([long] (Get-Prop $payload 'exp')).UtcDateTime

    return [pscustomobject]@{
        TenantId = [string] (Get-Prop $payload 'tid')
        Upn      = [string] (Get-Prop $payload 'upn')
        AppId    = [string] (Get-Prop $payload 'appid')
        Scopes   = @(([string] (Get-Prop $payload 'scp')) -split ' ' | Where-Object { $_ })
        Amr      = @(Get-Prop $payload 'amr')
        Acrs     = @(Get-Prop $payload 'acrs')
        Wids     = @(Get-Prop $payload 'wids')
        IssuedAt = $issuedAt
        Expires  = $expires
    }
}

#endregion helpers: values and tokens

#region helpers: engine

function Import-EngineModule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path
    )

    try {
        Import-Module -Name $Path -Force -ErrorAction Stop
    }
    catch {
        throw ("AzureApiEngine could not be imported from '{0}': {1}" -f $Path, $_.Exception.Message)
    }

    foreach ($commandName in @(
            'New-AzureApiEngine', 'Start-AzureApiEngine', 'Stop-AzureApiEngine', 'Remove-AzureApiEngine',
            'Connect-AzureApiEngine', 'Invoke-AzureApiRequest', 'Add-AzureApiRequest', 'Wait-AzureApiResult',
            'Get-AzureApiEngineStatus', 'Resolve-AzureTenantId', 'Set-AzureApiLogging')) {
        if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            throw "The module '$Path' does not provide the cmdlet '$commandName'."
        }
    }
}

function Resolve-TenantList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Governing,
        [Parameter(Mandatory)][string[]] $Governed
    )

    $fqdnPattern = '^(?=.{4,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'
    $tenants = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $entries = @([pscustomobject]@{
        Fqdn      = $Governing.Trim()
        Kind      = 'governing'
    }) + @(
        $Governed | ForEach-Object {
            [pscustomobject]@{
                Fqdn      = $_.Trim()
                Kind      = 'governed'
            }
        }
    )

    foreach ($entry in $entries) {
        if ($entry.Fqdn -notmatch $script:GuidPattern -and $entry.Fqdn -notmatch $fqdnPattern) {
            throw "Invalid tenant identifier '$($entry.Fqdn)'; expected an FQDN or a tenant GUID."
        }
    }

    foreach ($entry in $entries) {
        $identifier = [string] $entry.Fqdn
        $tenantId = [string] (Resolve-AzureTenantId -Tenant $identifier -TimeoutSeconds 20)

        if ($tenantId -notmatch $script:GuidPattern) {
            throw "The tenant ID of '$identifier' could not be resolved."
        }

        $tenantId = ([guid] $tenantId).ToString('D')

        if (-not $seen.Add($tenantId)) {
            throw "The tenant '$identifier' ($tenantId) is listed more than once; the governing tenant cannot also be a governed tenant."
        }

        $tenants.Add([pscustomobject]@{
            Fqdn                = $identifier
            TenantId            = $tenantId
            Kind                = $entry.Kind
            SignedInAccount     = ''
            Connected           = $false
            Claims               = $null
            ClaimsReady          = $false
            MfaReady             = $false
            MissingScopes        = @()
            ConsentReady         = $false
            PrincipalId          = $null
            ReadyForParallelProbe = $false
            PimReady             = $false
            ActiveRole           = $null
            EligibleRole         = $null
            PreflightReady       = $false
            ActivationReady      = $false
            ActivationBlockReason = ''
        })
    }

    return @($tenants)
}

function Invoke-EngineRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter(Mandatory)][string] $Url,
        [Parameter()][ValidateSet('GET', 'POST')][string] $Method = 'GET',
        [Parameter()][object] $Body
    )

    $parameters = @{
        Engine         = $Engine
        TenantId       = $TenantId
        Url            = $Url
        Method         = $Method
        TimeoutSeconds = 60
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.Body = $Body
    }

    $results = @(Invoke-AzureApiRequest @parameters)
    $failed = @($results | Where-Object { -not $_.Success })
    $items = [System.Collections.Generic.List[object]]::new()

    foreach ($result in $results) {
        if ($null -eq $result.Body) {
            continue
        }

        if ($result.Body -is [System.Array]) {
            foreach ($item in $result.Body) {
                $items.Add($item)
            }
        }
        else {
            $items.Add($result.Body)
        }
    }

    $reference = if ($failed.Count -gt 0) { $failed[0] } elseif ($results.Count -gt 0) { $results[0] } else { $null }
    $requestId = ''

    if ($null -ne $reference -and $reference.Headers.ContainsKey('request-id')) {
        $requestId = [string] $reference.Headers['request-id']
    }

    return [pscustomobject]@{
        Success    = ($results.Count -gt 0 -and $failed.Count -eq 0)
        StatusCode = if ($null -eq $reference) { 0 } else { [int] $reference.StatusCode }
        Error      = if ($failed.Count -gt 0) { [string] $failed[0].Error } else { '' }
        RequestId  = $requestId
        Items      = @($items)
    }
}

function Connect-EngineTenant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter()][string] $ClientId = ''
    )

    $parameters = @{
        Engine   = $Engine
        TenantId = $TenantId
    }

    if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
        $parameters.ClientId = $ClientId
    }

    $script:InteractiveSignIns++
    $connection = Connect-AzureApiEngine @parameters

    if ($null -eq $connection -or [string]::IsNullOrWhiteSpace([string] $connection.EffectiveTenant)) {
        throw "The interactive sign-in for tenant '$TenantId' ended without a token."
    }

    if ([string] $connection.EffectiveTenant -ne $TenantId) {
        throw (
            "The selected account signed in to tenant $($connection.EffectiveTenant); expected $TenantId. " +
            "Choose an account from tenant $TenantId and retry."
        )
    }

    return $connection
}

function Get-EngineRetryPolicy {
    [CmdletBinding()]
    param()

    # The Default profile of the engine retries every HTTP error up to five times with backoff (about 30 seconds
    # for a 403). Client errors are final here; only throttling and server errors are retried.
    $policy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
    $policy.DefaultMaxAttempts = 1

    foreach ($statusCode in 429, 502, 503, 504) {
        $policy.Rules.Add([AzureApiEngine.StatusCodeRule]@{
            FromStatusCode = $statusCode
            ToStatusCode   = $statusCode
            MaxAttempts    = 5
        })
    }

    return $policy
}

function Get-EngineTokenClaim {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter()][string] $ClientId = '',
        [Parameter()][switch] $NewSignIn
    )

    $effectiveClientId = if ([string]::IsNullOrWhiteSpace($ClientId)) { $script:GraphCliClientId } else { $ClientId }

    # PowerShell turns a plain $null into an empty string for a .NET string parameter. The engine builds its
    # MSAL client cache key from the redirect URI, so only a real null reaches the client that Connect-AzureApiEngine
    # created and the answer comes from its cache without a prompt.
    $redirectUri = if ($NewSignIn) { $script:LoopbackRedirectUri } else { [System.Management.Automation.Language.NullString]::Value }
    $scopes = [string[]] @($script:GraphDefaultScope)

    if ($NewSignIn) {
        $script:InteractiveSignIns++
    }

    $entry = $Engine.Msal.AcquireInteractiveAsync(
        $TenantId,
        $scopes,
        $effectiveClientId,
        $redirectUri,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()

    if (
        $null -eq $entry -or
        [string]::IsNullOrWhiteSpace([string] $entry.Token)
    ) {
        throw "The interactive sign-in for tenant '$TenantId' ended without a token."
    }

    try {
        if ($NewSignIn) {
            $storeKey = if ([string]::IsNullOrWhiteSpace([string] $entry.TenantId)) { $TenantId } else { [string] $entry.TenantId }
            $Engine.SetTokenForTenantAndScope($storeKey, $script:GraphDefaultScope, $entry)
        }

        return ConvertFrom-AccessToken -AccessToken ([string] $entry.Token)
    }
    finally {
        $entry = $null
    }
}

#endregion helpers: engine

#region helpers: PIM and Tenant Governance

function Get-PrincipalId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId
    )

    $me = Invoke-EngineRequest -Engine $Engine -TenantId $TenantId -Url ('{0}/me?$select=id,userPrincipalName' -f $script:GraphV1)

    if (-not $me.Success -or $me.Items.Count -eq 0) {
        throw ('GET /me failed (HTTP {0}): {1}' -f $me.StatusCode, $me.Error)
    }

    $principalId = [string] (Get-Prop $me.Items[0] 'id')

    if ($principalId -notmatch $script:GuidPattern) {
        throw 'The object ID of the signed-in account could not be read from /me.'
    }

    return $principalId
}

function Get-PimRoleInstance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter(Mandatory)][ValidateSet('Active', 'Eligible')][string] $Kind,
        [Parameter(Mandatory)][string] $RoleTemplateId
    )

    $collection = if ($Kind -eq 'Active') { 'roleAssignmentScheduleInstances' } else { 'roleEligibilityScheduleInstances' }
    $url = "{0}/roleManagement/directory/{1}/filterByCurrentUser(on='principal')" -f $script:GraphV1, $collection
    $response = Invoke-EngineRequest -Engine $Engine -TenantId $TenantId -Url $url

    if (-not $response.Success) {
        throw ('Reading the {0} PIM assignments failed (HTTP {1}): {2}' -f $Kind.ToLowerInvariant(), $response.StatusCode, $response.Error)
    }

    $now = [datetime]::UtcNow

    foreach ($instance in $response.Items) {
        if ([string] (Get-Prop $instance 'roleDefinitionId') -ne $RoleTemplateId) {
            continue
        }

        $scopeId = [string] (Get-Prop $instance 'directoryScopeId')

        if ($scopeId -and $scopeId -ne '/') {
            continue
        }

        $start = ConvertTo-UtcDateTime -Value (Get-Prop $instance 'startDateTime')
        $end = ConvertTo-UtcDateTime -Value (Get-Prop $instance 'endDateTime')

        if (($null -ne $start -and $start -gt $now.AddMinutes(2)) -or ($null -ne $end -and $end -le $now)) {
            continue
        }

        return [pscustomobject]@{
            RoleTemplateId   = $RoleTemplateId
            DirectoryScopeId = if ($scopeId) { $scopeId } else { '/' }
            StartUtc         = $start
            EndUtc           = $end
        }
    }

    return $null
}

function Enable-PimRole {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter(Mandatory)][string] $PrincipalId,
        [Parameter(Mandatory)][string] $RoleTemplateId,
        [Parameter(Mandatory)][int] $DurationMinutes,
        [Parameter(Mandatory)][string] $Justification
    )

    $body = [ordered]@{
        action           = 'selfActivate'
        principalId      = $PrincipalId
        roleDefinitionId = $RoleTemplateId
        directoryScopeId = '/'
        justification    = $Justification
        scheduleInfo     = [ordered]@{
            startDateTime = [datetime]::UtcNow.ToString('o')
            expiration    = [ordered]@{
                type     = 'AfterDuration'
                duration = [System.Xml.XmlConvert]::ToString([timespan]::FromMinutes($DurationMinutes))
            }
        }
    }

    $url = '{0}/roleManagement/directory/roleAssignmentScheduleRequests' -f $script:GraphV1
    $response = Invoke-EngineRequest -Engine $Engine -TenantId $TenantId -Url $url -Method POST -Body $body

    if (-not $response.Success) {
        throw ('The activation was rejected (HTTP {0}): {1}' -f $response.StatusCode, $response.Error)
    }

    $status = if ($response.Items.Count -gt 0) { [string] (Get-Prop $response.Items[0] 'status') } else { '' }

    if ($status -in @('PendingApproval', 'PendingAdminDecision', 'Denied', 'Failed', 'Canceled', 'Revoked')) {
        throw "The activation did not complete (status $status)."
    }

    return $status
}

function Wait-PimRoleActive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][string] $TenantId,
        [Parameter(Mandatory)][string] $RoleTemplateId,
        [Parameter()][int] $TimeoutSeconds = 60
    )

    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2

    while ($true) {
        $active = Get-PimRoleInstance -Engine $Engine -TenantId $TenantId -Kind Active -RoleTemplateId $RoleTemplateId

        if ($null -ne $active) {
            return $active
        }

        if ([datetime]::UtcNow.AddSeconds($delay) -gt $deadline) {
            throw "The role is not visible as an active assignment after $TimeoutSeconds seconds."
        }

        Start-Sleep -Seconds $delay
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Test-GovernanceApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][object] $Tenant
    )

    $url = if ($Tenant.Kind -eq 'governing') {
        '{0}/directory/tenantGovernance/settings' -f $script:GraphV1
    }
    else {
        $filter = "governedTenantId eq '{0}'" -f $Tenant.TenantId
        '{0}/directory/tenantGovernance/governanceInvitations?$filter={1}' -f $script:GraphV1, [uri]::EscapeDataString($filter)
    }

    return Invoke-EngineRequest -Engine $Engine -TenantId $Tenant.TenantId -Url $url
}

#endregion helpers: PIM and Tenant Governance

#region tenant processing

function Write-GovernanceApiResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Tenant,
        [Parameter(Mandatory)][string] $Check,
        [Parameter(Mandatory)][object] $Probe,
        [Parameter(Mandatory)][bool] $RoleExpected
    )

    if ($Probe.Success) {
        Add-CheckResult -Tenant $Tenant -Check $Check -Status pass -Detail ('HTTP {0}' -f $Probe.StatusCode)
        return $true
    }

    $detail = 'HTTP {0}: {1} (request-id {2})' -f $Probe.StatusCode, $Probe.Error, $Probe.RequestId
    $status = if ($Probe.StatusCode -eq 403 -and -not $RoleExpected) { 'warn' } else { 'fail' }
    Add-CheckResult -Tenant $Tenant -Check $Check -Status $status -Detail $detail
    return $status -ne 'fail'
}

function Add-DependentPreflightSkip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Tenant,

        [Parameter(Mandatory)]
        [string] $Reason,

        [Parameter()]
        [string[]] $Checks = @('pim-state', 'role-in-token', 'governance-api')
    )

    foreach ($check in $Checks) {
        Add-CheckResult -Tenant $Tenant -Check $check -Status skipped -Detail $Reason
    }
}

function Write-TenantPreflightBlocked {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Tenant,

        [Parameter(Mandatory)]
        [string] $Reason
    )

    $Tenant.PreflightReady = $false
    $Tenant.ActivationReady = $false
    $Tenant.ActivationBlockReason = $Reason
}

function Test-TenantReadiness {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][object] $Tenant,
        [Parameter(Mandatory)][string] $RoleName,
        [Parameter()][string] $ClientId = ''
    )

    $name = [string] $Tenant.Fqdn
    $tenantId = [string] $Tenant.TenantId
    $roleId = [string] $script:RoleTemplateIds[$RoleName]

    Write-Information ('Tenant: {0} ({1}, {2})' -f $name, $tenantId, $Tenant.Kind)
    Write-Information '|- sign-in account       selected interactively by the operator'

    try {
        $connectParameters = @{
            Engine   = $Engine
            TenantId = $tenantId
            ClientId = $ClientId
        }
        $connection = Connect-EngineTenant @connectParameters
    }
    catch {
        Write-Warning ("Sign-in did not complete for {0} ({1}): {2}" -f $name, $tenantId, $_.Exception.Message)
        Add-CheckResult -Tenant $name -Check 'connect' -Status fail -Detail $_.Exception.Message
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'interactive sign-in failed'
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: interactive sign-in failed' `
            -Checks @('token-claims', 'consent-scopes', 'mfa-claim', 'pim-state', 'role-in-token', 'governance-api')
        return
    }

    $Tenant.Connected = $true
    $connectedAccount = [string] (Get-Prop $connection 'Account')

    if ([string]::IsNullOrWhiteSpace($connectedAccount)) {
        $connectedAccount = '(reported in token-claims)'
    }

    Add-CheckResult -Tenant $name -Check 'connect' -Status pass `
        -Detail ('account {0}; token expires {1:u}' -f $connectedAccount, $connection.ExpiresAt)

    try {
        $claimParameters = @{
            Engine   = $Engine
            TenantId = $tenantId
            ClientId = $ClientId
        }
        $claims = Get-EngineTokenClaim @claimParameters
    }
    catch {
        Write-Warning ("Sign-in did not complete for {0} ({1}): {2}" -f $name, $tenantId, $_.Exception.Message)
        Add-CheckResult -Tenant $name -Check 'token-claims' -Status fail -Detail $_.Exception.Message
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'token claims could not be read'
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: token claims could not be read' `
            -Checks @('consent-scopes', 'mfa-claim', 'pim-state', 'role-in-token', 'governance-api')
        return
    }

    $Tenant.Claims = $claims
    $lifetime = [int] ($claims.Expires - $claims.IssuedAt).TotalMinutes
    $account = if ($claims.Upn) {
        [string] $claims.Upn
    }
    else {
        [string] (Get-Prop $connection 'Account')
    }
    $tenantMatches = $claims.TenantId -eq $tenantId
    $displayAccount = if ([string]::IsNullOrWhiteSpace($account)) {
        '(account unavailable)'
    }
    else {
        $account
    }
    $displayTenantId = if ([string]::IsNullOrWhiteSpace([string] $claims.TenantId)) {
        '(tenant unavailable)'
    }
    else {
        [string] $claims.TenantId
    }
    Write-Information "Signed in as $displayAccount in $displayTenantId."
    Add-CheckResult -Tenant $name -Check 'token-claims' -Status $(if ($tenantMatches) { 'pass' } else { 'fail' }) `
        -Detail ('{0}; client {1}; lifetime {2} min; tid {3}' -f $(if ($account) { $account } else { '(no account claim)' }), $claims.AppId, $lifetime, $claims.TenantId)
    $Tenant.ClaimsReady = $tenantMatches

    if (-not $tenantMatches) {
        Add-CheckResult -Tenant $name -Check 'tenant-check' -Status fail `
            -Detail ("signed in to '$($claims.TenantId)'; expected '$tenantId'")
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'the access token belongs to another tenant'
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: the access token has the wrong tenant ID' `
            -Checks @('consent-scopes', 'mfa-claim', 'pim-state', 'role-in-token', 'governance-api')
        return
    }

    if ([string]::IsNullOrWhiteSpace($account)) {
        Add-CheckResult -Tenant $name -Check 'tenant-check' -Status fail `
            -Detail "the token exposes no account identifier for tenant '$tenantId'"
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'the token exposes no account identifier'
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: no signed-in account identifier' `
            -Checks @('consent-scopes', 'mfa-claim', 'pim-state', 'role-in-token', 'governance-api')
        return
    }

    $Tenant.SignedInAccount = $account
    Add-CheckResult -Tenant $name -Check 'tenant-check' -Status pass `
        -Detail ("signed in to expected tenant '$tenantId' as '$account'")

    $missing = @($script:RequiredScopes[[string] $Tenant.Kind] | Where-Object { $claims.Scopes -notcontains $_ })
    $Tenant.MissingScopes = $missing

    if ($missing.Count -eq 0) {
        Add-CheckResult -Tenant $name -Check 'consent-scopes' -Status pass -Detail ('all {0} required scopes in the token' -f @($script:RequiredScopes[[string] $Tenant.Kind]).Count)
    }
    else {
        Add-CheckResult -Tenant $name -Check 'consent-scopes' -Status fail -Detail ('missing: {0}' -f ($missing -join ', '))
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason ('delegated consent is missing: {0}' -f ($missing -join ', '))
    }

    $mfaDetail = 'amr: {0}' -f ($(if ($claims.Amr.Count) { $claims.Amr -join ', ' } else { '(none)' }))

    if ($claims.Acrs.Count -gt 0) {
        $mfaDetail += '; acrs: ' + ($claims.Acrs -join ', ')
    }

    Add-CheckResult -Tenant $name -Check 'mfa-claim' -Status $(if ($claims.Amr -contains 'mfa') { 'pass' } else { 'warn' }) -Detail $mfaDetail
    $Tenant.MfaReady = $claims.Amr -contains 'mfa'
    $Tenant.ConsentReady = $missing.Count -eq 0

    if (-not $Tenant.ConsentReady) {
        Add-DependentPreflightSkip -Tenant $name `
            -Reason ('blocked: missing delegated scopes: {0}' -f ($missing -join ', '))
        return
    }

    try {
        $principalId = Get-PrincipalId -Engine $Engine -TenantId $tenantId
        $active = Get-PimRoleInstance -Engine $Engine -TenantId $tenantId -Kind Active -RoleTemplateId $roleId
        $eligible = if ($null -eq $active) {
            Get-PimRoleInstance -Engine $Engine -TenantId $tenantId -Kind Eligible -RoleTemplateId $roleId
        }
        else {
            $null
        }
    }
    catch {
        Add-CheckResult -Tenant $name -Check 'pim-state' -Status fail -Detail $_.Exception.Message
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'active and eligible role state could not be read'
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: PIM role state could not be read' `
            -Checks @('role-in-token', 'governance-api')
        return
    }

    $Tenant.PrincipalId = $principalId
    $Tenant.ReadyForParallelProbe = $true
    $Tenant.ActiveRole = $active
    $Tenant.EligibleRole = $eligible

    if ($null -ne $active) {
        $until = if ($active.EndUtc) { ' until {0:u}' -f $active.EndUtc } else { '' }
        Add-CheckResult -Tenant $name -Check 'pim-state' -Status pass -Detail ("'{0}' is active{1}" -f $RoleName, $until)
    }
    elseif ($null -ne $eligible) {
        Add-CheckResult -Tenant $name -Check 'pim-state' -Status info -Detail ("'{0}' is eligible, not active" -f $RoleName)
    }
    else {
        Add-CheckResult -Tenant $name -Check 'pim-state' -Status fail -Detail ("'{0}' is neither active nor eligible for this account" -f $RoleName)
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason ('the account has no active or eligible assignment for {0}' -f $RoleName)
        Add-DependentPreflightSkip -Tenant $name -Reason 'blocked: the selected role is neither active nor eligible' `
            -Checks @('role-in-token', 'governance-api')
        return
    }

    $Tenant.PimReady = $true
    $inToken = $claims.Wids -contains $roleId

    if ($null -ne $active -and $inToken) {
        Add-CheckResult -Tenant $name -Check 'role-in-token' -Status pass -Detail 'wids contains the role'
    }
    elseif ($null -ne $active) {
        Add-CheckResult -Tenant $name -Check 'role-in-token' -Status warn -Detail 'role is active but not in wids: the token was issued before the role'
    }
    else {
        Add-CheckResult -Tenant $name -Check 'role-in-token' -Status info -Detail ('role not active; wids contains it: {0}' -f $inToken)
    }

    $probe = Test-GovernanceApi -Engine $Engine -Tenant $Tenant
    $Tenant.PreflightReady = Write-GovernanceApiResult `
        -Tenant $name `
        -Check 'governance-api' `
        -Probe $probe `
        -RoleExpected ($null -ne $active -and $inToken)

    if (-not $Tenant.PreflightReady) {
        Write-TenantPreflightBlocked -Tenant $Tenant -Reason 'the Tenant Governance probe failed unexpectedly'
        return
    }

    $requiresActivation = $null -ne $eligible -and $null -eq $active
    $Tenant.ActivationReady = -not $requiresActivation -or $Tenant.MfaReady

    if (-not $Tenant.ActivationReady) {
        $Tenant.ActivationBlockReason = 'the selected role is eligible, but the access token has no MFA claim'
    }
    else {
        $Tenant.ActivationBlockReason = ''
    }
}

function Invoke-TenantActivation {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][object] $Tenant,
        [Parameter(Mandatory)][string] $RoleName,
        [Parameter()][int] $DurationMinutes = 60,
        [Parameter()][ValidateNotNullOrEmpty()]
        [string] $Justification = 'Governance engine evaluation (Test-GovernanceEngineFit.ps1)',
        [Parameter()][string] $ClientId = ''
    )

    $name = [string] $Tenant.Fqdn
    $tenantId = [string] $Tenant.TenantId
    $roleId = [string] $script:RoleTemplateIds[$RoleName]
    $active = $Tenant.ActiveRole
    $eligible = $Tenant.EligibleRole

    if ($null -eq $active -and $null -eq $eligible) {
        Add-CheckResult -Tenant $name -Check 'activation' -Status fail -Detail 'nothing to activate'
        return
    }

    if ($null -eq $active) {
        $action = 'activate the PIM role for {0} minutes' -f $DurationMinutes

        if (-not $PSCmdlet.ShouldProcess(('{0} ({1})' -f $RoleName, $name), $action)) {
            Add-CheckResult -Tenant $name -Check 'activation' -Status skipped -Detail ("WhatIf: would {0}" -f $action)
            return
        }

        try {
            $status = Enable-PimRole `
                -Engine $Engine `
                -TenantId $tenantId `
                -PrincipalId ([string] $Tenant.PrincipalId) `
                -RoleTemplateId $roleId `
                -DurationMinutes $DurationMinutes `
                -Justification $Justification
            $active = Wait-PimRoleActive `
                -Engine $Engine `
                -TenantId $tenantId `
                -RoleTemplateId $roleId
        }
        catch {
            Add-CheckResult -Tenant $name -Check 'activation' -Status fail -Detail $_.Exception.Message
            return
        }

        $Tenant.ActiveRole = $active
        $Tenant.EligibleRole = $null
        Add-CheckResult -Tenant $name -Check 'activation' -Status pass `
            -Detail (
                'status {0}; sent with the sign-in token (amr: {1}), no extra prompt' -f
                $status,
                ($Tenant.Claims.Amr -join ', ')
            )
    }
    else {
        Add-CheckResult -Tenant $name -Check 'activation' -Status skipped -Detail 'role was already active'

        if ($WhatIfPreference) {
            return
        }
    }

    try {
        $silentParameters = @{
            Engine   = $Engine
            TenantId = $tenantId
            ClientId = $ClientId
        }
        $silent = Get-EngineTokenClaim @silentParameters
    }
    catch {
        Add-CheckResult -Tenant $name -Check 'token-silent' -Status fail -Detail $_.Exception.Message
        return
    }

    $expectedAccount = [string] $Tenant.SignedInAccount

    if (
        [string]::IsNullOrWhiteSpace($expectedAccount) -and
        $null -ne $Tenant.Claims
    ) {
        $expectedAccount = [string] $Tenant.Claims.Upn
    }

    $requiredScopes = @($script:RequiredScopes[[string] $Tenant.Kind])
    $silentMissingScopes = @($requiredScopes | Where-Object { $silent.Scopes -notcontains $_ })

    if (
        $silent.TenantId -ne $tenantId -or
        $silentMissingScopes.Count -gt 0 -or
        [string]::IsNullOrWhiteSpace([string] $silent.Upn) -or
        -not [string]::Equals(
            [string] $silent.Upn,
            $expectedAccount,
            [System.StringComparison]::OrdinalIgnoreCase
        )
    ) {
        Add-CheckResult -Tenant $name -Check 'token-silent' -Status fail -Detail (
            "cached token identity is not the validated sign-in; tid '$($silent.TenantId)', " +
            "account '$($silent.Upn)', missing scopes '$($silentMissingScopes -join ', ')'"
        )
        return
    }

    $silentHasRole = $silent.Wids -contains $roleId
    Add-CheckResult -Tenant $name -Check 'token-silent' -Status $(if ($silentHasRole) { 'pass' } else { 'warn' }) `
        -Detail ('engine answered without a prompt; issued {0:u}; role in wids: {1}' -f $silent.IssuedAt, $silentHasRole)

    $current = $silent

    if (-not $silentHasRole) {
        Write-Information '|-> The token predates the role. Second interactive sign-in (new MSAL client) follows.'

        try {
            $freshParameters = @{
                Engine    = $Engine
                TenantId  = $tenantId
                ClientId  = $ClientId
                NewSignIn = $true
            }
            $current = Get-EngineTokenClaim @freshParameters
        }
        catch {
            Write-Warning ("Sign-in did not complete for {0} ({1}): {2}" -f $name, $tenantId, $_.Exception.Message)
            Add-CheckResult -Tenant $name -Check 'token-fresh' -Status fail -Detail $_.Exception.Message
            return
        }

        $freshMissingScopes = @($requiredScopes | Where-Object { $current.Scopes -notcontains $_ })
        $freshDisplayAccount = if ([string]::IsNullOrWhiteSpace([string] $current.Upn)) {
            '(account unavailable)'
        }
        else {
            [string] $current.Upn
        }
        $freshDisplayTenantId = if ([string]::IsNullOrWhiteSpace([string] $current.TenantId)) {
            '(tenant unavailable)'
        }
        else {
            [string] $current.TenantId
        }
        Write-Information "Signed in as $freshDisplayAccount in $freshDisplayTenantId."
        $freshIdentityValid = (
            $current.TenantId -eq $tenantId -and
            $freshMissingScopes.Count -eq 0 -and
            -not [string]::IsNullOrWhiteSpace([string] $current.Upn) -and
            [string]::Equals(
                [string] $current.Upn,
                $expectedAccount,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        )

        if (-not $freshIdentityValid) {
            Add-CheckResult -Tenant $name -Check 'token-fresh' -Status fail -Detail (
                "renewed sign-in did not preserve the validated identity; expected account '$expectedAccount' " +
                "in tenant '$tenantId', got account '$($current.Upn)' in tenant '$($current.TenantId)', " +
                "missing scopes '$($freshMissingScopes -join ', ')'"
            )
            return
        }

        $freshHasRole = $current.Wids -contains $roleId
        Add-CheckResult -Tenant $name -Check 'token-fresh' -Status $(if ($freshHasRole) { 'pass' } else { 'fail' }) `
            -Detail (
                'issued {0:u}; role in wids: {1}; amr before: {2}, after: {3}' -f
                $current.IssuedAt,
                $freshHasRole,
                ($Tenant.Claims.Amr -join ','),
                ($current.Amr -join ',')
            )

        if (-not $freshHasRole) {
            return
        }
    }

    $Tenant.Claims = $current
    $probeAfter = Test-GovernanceApi -Engine $Engine -Tenant $Tenant
    $null = Write-GovernanceApiResult `
        -Tenant $name `
        -Check 'governance-api-after' `
        -Probe $probeAfter `
        -RoleExpected $true
}

function Confirm-ActivationReadiness {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Tenants
    )

    $blocked = @($Tenants | Where-Object { -not $_.ActivationReady })

    if ($blocked.Count -eq 0) {
        Add-CheckResult -Tenant '(all tenants)' -Check 'activation-gate' -Status pass `
            -Detail ('all {0} tenant(s) passed consent, role, MFA and governance preflight' -f $Tenants.Count)
        return $true
    }

    $reasonLines = [System.Collections.Generic.List[string]]::new()

    foreach ($tenant in $blocked) {
        $reason = [string] $tenant.ActivationBlockReason

        if ([string]::IsNullOrWhiteSpace($reason)) {
            $reason = 'tenant preflight did not complete'
        }

        Add-CheckResult -Tenant ([string] $tenant.Fqdn) -Check 'activation' -Status skipped `
            -Detail ("not attempted; no PIM writes will be sent: $reason")
        $reasonLines.Add(('{0}: {1}' -f $tenant.Fqdn, $reason)) > $null
    }

    $primaryFailure = @(
        $script:CheckResults | Where-Object {
            $_.Tenant -ne '(all tenants)' -and
            $_.Check -ne 'activation' -and
            $_.Status -eq 'fail'
        }
    )
    $gateStatus = if ($primaryFailure.Count -gt 0) { 'skipped' } else { 'fail' }

    Add-CheckResult -Tenant '(all tenants)' -Check 'activation-gate' -Status $gateStatus `
        -Detail ('blocked before any PIM write; {0}' -f ($reasonLines -join '; '))
    return $false
}

function Test-ParallelRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][object[]] $Tenants,
        [Parameter()][int] $TimeoutSeconds = 60
    )

    $connected = @(
        $Tenants | Where-Object {
            $_.Connected -and
            $null -ne $_.Claims -and
            $_.ReadyForParallelProbe
        }
    )
    $name = '(all tenants)'

    if ($connected.Count -lt 2) {
        Add-CheckResult -Tenant $name -Check 'parallel-requests' -Status skipped `
            -Detail 'fewer than two tenants passed the /me readiness probe'
        return
    }

    # The results are read from the global result queue. Wait-AzureApiResult can return an empty list when the
    # request has already finished before the wait starts (the engine drops the tracker on completion).
    $expected = @{}

    foreach ($tenant in $connected) {
        $url = '{0}/me?$select=id,userPrincipalName' -f $script:GraphV1
        $parentId = [string] (Add-AzureApiRequest -Engine $Engine -TenantId $tenant.TenantId -Url $url)
        $expected[$parentId] = $tenant
    }

    $answers = @{}
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)

    while ($answers.Count -lt $expected.Count -and [datetime]::UtcNow -lt $deadline) {
        foreach ($result in @(Get-AzureApiResult -Engine $Engine -All)) {
            $parentId = [string] $result.ParentRequestId

            if ($expected.ContainsKey($parentId)) {
                $answers[$parentId] = $result
            }
        }

        if ($answers.Count -lt $expected.Count) {
            Start-Sleep -Milliseconds 100
        }
    }

    $mismatches = [System.Collections.Generic.List[string]]::new()

    foreach ($parentId in $expected.Keys) {
        $tenant = $expected[$parentId]

        if (-not $answers.ContainsKey($parentId)) {
            $mismatches.Add(('{0}: no answer within {1} seconds' -f $tenant.Fqdn, $TimeoutSeconds))
            continue
        }

        $result = $answers[$parentId]

        if (-not $result.Success) {
            $mismatches.Add(('{0}: request failed ({1})' -f $tenant.Fqdn, $result.Error))
            continue
        }

        $upn = [string] (Get-Prop $result.Body 'userPrincipalName')
        $expectedUpn = [string] $tenant.Claims.Upn

        if ($expectedUpn -and $upn -ne $expectedUpn) {
            $mismatches.Add(('{0}: answered for {1}, token belongs to {2}' -f $tenant.Fqdn, $upn, $expectedUpn))
        }
    }

    $tokenCount = [int] (Get-AzureApiEngineStatus -Engine $Engine).TokenEntryCount

    if ($mismatches.Count -eq 0) {
        Add-CheckResult -Tenant $name -Check 'parallel-requests' -Status pass `
            -Detail ('{0} tenants, {0} requests in flight, every answer matches its own tenant; engine holds {1} token entries' -f $connected.Count, $tokenCount)
    }
    else {
        Add-CheckResult -Tenant $name -Check 'parallel-requests' -Status fail -Detail ($mismatches -join '; ')
    }
}

function Invoke-EngineFit {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object] $Engine,
        [Parameter(Mandatory)][object[]] $Tenants,
        [Parameter(Mandatory)][string] $RoleName,
        [Parameter()][switch] $Activate,
        [Parameter()][int] $DurationMinutes = 60,
        [Parameter()][ValidateNotNullOrEmpty()]
        [string] $Justification = 'Governance engine evaluation (Test-GovernanceEngineFit.ps1)',
        [Parameter()][string] $ClientId = ''
    )

    $separator = '-' * 60

    foreach ($tenant in $Tenants) {
        try {
            $parameters = @{
                Engine          = $Engine
                Tenant          = $tenant
                RoleName        = $RoleName
                ClientId        = $ClientId
            }
            Test-TenantReadiness @parameters
        }
        catch {
            Add-CheckResult -Tenant ([string] $tenant.Fqdn) -Check 'unexpected-error' -Status fail -Detail $_.Exception.Message
            Write-TenantPreflightBlocked -Tenant $tenant -Reason 'unexpected preflight error'
        }
        finally {
            Write-Information $separator
        }
    }

    if ($Activate -and (Confirm-ActivationReadiness -Tenants $Tenants)) {
        foreach ($tenant in $Tenants) {
            try {
                $parameters = @{
                    Engine          = $Engine
                    Tenant          = $tenant
                    RoleName        = $RoleName
                    DurationMinutes = $DurationMinutes
                    Justification   = $Justification
                    ClientId        = $ClientId
                }
                Invoke-TenantActivation @parameters -WhatIf:$WhatIfPreference
            }
            catch {
                Add-CheckResult -Tenant ([string] $tenant.Fqdn) -Check 'unexpected-error' -Status fail -Detail $_.Exception.Message
            }
            finally {
                Write-Information $separator
            }
        }
    }

    try {
        Write-Information 'All tenants:'
        Test-ParallelRequest -Engine $Engine -Tenants $Tenants
    }
    catch {
        Add-CheckResult -Tenant '(all tenants)' -Check 'parallel-requests' -Status fail -Detail $_.Exception.Message
    }
}

#endregion tenant processing

# Dot-sourcing loads the functions only (used by tests).
if ($MyInvocation.InvocationName -eq '.') {
    return
}

#region execution

$engine = $null
$engineStarted = $false

try {
    Import-EngineModule -Path $EngineModulePath

    $moduleVersion = (Get-Module -Name AzureApiEngine | Select-Object -First 1).Version
    Write-Information ('PowerShell {0}, {1}, AzureApiEngine {2}' -f $PSVersionTable.PSVersion, [System.Runtime.InteropServices.RuntimeInformation]::FrameworkDescription, $moduleVersion)
    Write-Information ("Role to check: '{0}'. Activation {1}." -f $ActivationRole, $(if ($Activate) { 'enabled (-Activate)' } else { 'off (read-only)' }))

    $tenantParameters = @{
        Governing = $GoverningTenantFqdn
        Governed  = $GovernedTenantFqdn
    }
    $tenants = @(Resolve-TenantList @tenantParameters)

    $engine = New-AzureApiEngine -RetryPolicyConfig (Get-EngineRetryPolicy) -DisableBatch -ValueFlattening Flatten -Concurrency 2

    if ($Diagnostic) {
        $null = Set-AzureApiLogging -Engine $engine -EnableConsole -Level Information
    }

    Start-AzureApiEngine -Engine $engine
    $engineStarted = $true

    $fitParameters = @{
        Engine          = $engine
        Tenants         = $tenants
        RoleName        = $ActivationRole
        Activate        = $Activate
        DurationMinutes = $RoleActivationDurationMinutes
        Justification   = $RoleActivationJustification
        ClientId        = $ClientId
    }
    Invoke-EngineFit @fitParameters -WhatIf:$WhatIfPreference
}
catch {
    Add-CheckResult -Tenant '(script)' -Check 'execution' -Status fail -Detail $_.Exception.Message
}
finally {
    if ($engineStarted) {
        try {
            Stop-AzureApiEngine -Engine $engine -TimeoutSeconds 30
        }
        catch {
            Add-CheckResult -Tenant '(script)' -Check 'engine-stop' -Status fail -Detail $_.Exception.Message
        }
    }

    if ($null -ne $engine) {
        try {
            Remove-AzureApiEngine -Engine $engine
        }
        catch {
            Add-CheckResult -Tenant '(script)' -Check 'engine-remove' -Status fail -Detail $_.Exception.Message
        }
    }
}

Write-CheckSummary

if (@($script:CheckResults | Where-Object { $_.Tenant -ne '(script)' }).Count -gt 0) {
    Write-EvaluationAnswer
}

$failedChecks = @($script:CheckResults | Where-Object { $_.Status -eq 'fail' })

if ($failedChecks.Count -gt 0) {
    throw ('The evaluation ended with {0} failed check(s).' -f $failedChecks.Count)
}

Write-Information 'All checks passed.'

#endregion execution
